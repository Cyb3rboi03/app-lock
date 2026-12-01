import CoreVideo
import Foundation
import Testing
@testable import AppLockCore

private final class MockMonitorDelegate: MobileMonitorDelegate, @unchecked Sendable {
    let theftDir: URL
    let apkFileURL: URL?
    var didLockAll = false
    var relockedIDs: [UUID] = []
    var lockedPaths: [String] = []
    var unlockedAppIDs: [UUID] = []
    var unlockedFileIDs: [UUID] = []
    var clearedPhotos = false
    var clearedActivity = false
    let sampleAppID = UUID()
    let sampleFileID = UUID()

    init(theftDir: URL, apkFileURL: URL? = nil) {
        self.theftDir = theftDir
        self.apkFileURL = apkFileURL
    }

    func monitorStatusSnapshot() -> RemoteMonitorStatusSnapshot {
        RemoteMonitorStatusSnapshot(
            deviceName: "TestMac",
            hardwareID: "ABCDEF123456",
            lockedAppsCount: 1,
            unlockedAppsCount: didLockAll ? 0 : 1,
            lockedFilesCount: 1,
            unlockedFilesCount: 0,
            theftPhotoCount: clearedPhotos ? 0 : 1,
            apps: [
                .init(id: sampleAppID, displayName: "WhatsApp", bundleIdentifier: "net.whatsapp.WhatsApp", path: "/Applications/WhatsApp.app", mode: "Instant Lock", state: didLockAll ? "locked" : "unlocked", isLocked: didLockAll, isProtected: true, canToggleLock: true, isDirectory: false)
            ],
            files: [
                .init(id: sampleFileID, displayName: "Secret.pdf", path: "/tmp/Secret.pdf", mode: "AES-256", state: "locked", isLocked: true, isProtected: true, canToggleLock: true, isDirectory: false)
            ]
        )
    }

    func monitorRecentEvents(limit: Int) -> [AuditEvent] {
        clearedActivity ? [] : [AuditEvent(kind: .intruderCaptured, appName: "WhatsApp", detail: "Theft photo saved")]
    }

    func monitorTheftDirectory() -> URL { theftDir }

    func monitorAPKFileURL() -> URL? { apkFileURL }

    func monitorLockAll() {
        didLockAll = true
    }

    func monitorRelockItem(id: UUID) -> Bool {
        relockedIDs.append(id)
        return id == sampleAppID || id == sampleFileID
    }

    func monitorLockApp(path: String?, bundleIdentifier: String?) -> Bool {
        if let path { lockedPaths.append(path) }
        return path != nil || bundleIdentifier != nil
    }

    func monitorUnlockApp(id: UUID?, bundleIdentifier: String?, path: String?, faceImageData: Data?) -> RemoteUnlockResult {
        guard let faceImageData, !faceImageData.isEmpty else {
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "Face photo required")
        }
        if let id { unlockedAppIDs.append(id) }
        return RemoteUnlockResult(ok: true, statusCode: 200, message: "Face verified", similarityScore: 0.92)
    }

    func monitorUnlockFile(id: UUID, faceImageData: Data?) -> RemoteUnlockResult {
        guard let faceImageData, !faceImageData.isEmpty else {
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "Face photo required")
        }
        unlockedFileIDs.append(id)
        return RemoteUnlockResult(ok: true, statusCode: 200, message: "Face verified", similarityScore: 0.91)
    }

    func monitorClearTheftPhotos() -> Int {
        clearedPhotos = true
        return 1
    }

    func monitorClearRecentActivity() -> Bool {
        clearedActivity = true
        return true
    }
}

@Suite("Mobile Monitor Server & Tunnel Parser")
struct MobileMonitorTests {
    @Test("HTTP router enforces token auth, serves status & theft photos, blocks traversal, and triggers remote lock")
    func serverEndToEndRouting() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-monitor-test-\(UUID().uuidString)", isDirectory: true)
        let theftDir = tempDir.appendingPathComponent("theft", isDirectory: true)
        try FileManager.default.createDirectory(at: theftDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 80, 60, kCVPixelFormatType_32BGRA, nil, &pb)
        let savedPhoto = try TheftCaptureManager(overrideDirectory: theftDir)
            .savePhoto(from: try #require(pb), appName: "WhatsApp", reason: .wrongPassword)

        let apkStubURL = tempDir.appendingPathComponent("AppLockMonitor.apk")
        try Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]).write(to: apkStubURL)

        let delegate = MockMonitorDelegate(theftDir: theftDir, apkFileURL: apkStubURL)
        let server = MobileMonitorServer(token: "super-secret-token-1234", delegate: delegate)

        // 0. APK direct download endpoint works without token and serves ZIP/APK magic bytes
        let apkRes = server.evaluateRawHTTPRequest(Data("GET /download/AppLockMonitor.apk HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        #expect(apkRes.statusCode == 200)
        #expect(apkRes.body.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]))
        #expect(apkRes.headers.contains("application/vnd.android.package-archive"))

        // 1. Unauthorized request MUST return 401
        let unauth = server.evaluateRawHTTPRequest(Data("GET /api/status HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        #expect(unauth.statusCode == 401)

        // 2. Authorized status request returns snapshot
        let statusRes = server.evaluateRawHTTPRequest(
            Data("GET /api/status HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\n\r\n".utf8)
        )
        #expect(statusRes.statusCode == 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(RemoteMonitorStatusSnapshot.self, from: statusRes.body)
        #expect(snapshot.deviceName == "TestMac")
        #expect(snapshot.apps.count == 1)

        // 3. Theft list & photo download work via token query param too
        let photoRes = server.evaluateRawHTTPRequest(
            Data("GET /api/theft/photo/\(savedPhoto.lastPathComponent)?token=super-secret-token-1234 HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
        )
        #expect(photoRes.statusCode == 200)
        #expect(photoRes.body.prefix(2) == Data([0xFF, 0xD8]))

        // 4. Path traversal is rejected with 400
        let badRes = server.evaluateRawHTTPRequest(
            Data("GET /api/theft/photo/..%2Fsecret.jpg HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\n\r\n".utf8)
        )
        #expect(badRes.statusCode == 400)

        // 5. Remote lock-all triggers delegate
        let lockRes = server.evaluateRawHTTPRequest(
            Data("POST /api/lock-all HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\n\r\n".utf8)
        )
        #expect(lockRes.statusCode == 200)
        #expect(delegate.didLockAll)

        // 6. Remote app lock/unlock, file unlock, clear theft photos, and clear recent activity
        let lockAppBody = "{\"path\":\"/Applications/Safari.app\",\"bundleIdentifier\":\"com.apple.Safari\"}"
        let lockAppRes = server.evaluateRawHTTPRequest(
            Data("POST /api/app/lock HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\nContent-Type: application/json\r\n\r\n\(lockAppBody)".utf8)
        )
        #expect(lockAppRes.statusCode == 200)
        #expect(delegate.lockedPaths == ["/Applications/Safari.app"])

        // Unlock without face image MUST be rejected with 403
        let unlockNoFace = server.evaluateRawHTTPRequest(
            Data("POST /api/app/unlock HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\nContent-Type: application/json\r\n\r\n{\"id\":\"\(delegate.sampleAppID.uuidString)\"}".utf8)
        )
        #expect(unlockNoFace.statusCode == 403)

        let fakeSelfieB64 = Data(repeating: 0xAB, count: 120_000).base64EncodedString()
        let unlockAppBody = "{\"id\":\"\(delegate.sampleAppID.uuidString)\",\"faceImageBase64\":\"\(fakeSelfieB64)\"}"
        let unlockAppRes = server.evaluateRawHTTPRequest(
            Data("POST /api/app/unlock HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\nContent-Type: application/json\r\n\r\n\(unlockAppBody)".utf8)
        )
        #expect(unlockAppRes.statusCode == 200)
        #expect(delegate.unlockedAppIDs == [delegate.sampleAppID])

        let unlockFileRes = server.evaluateRawHTTPRequest(
            Data("POST /api/file/unlock/\(delegate.sampleFileID.uuidString) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\nContent-Type: application/json\r\n\r\n{\"faceImageBase64\":\"\(fakeSelfieB64)\"}".utf8)
        )
        #expect(unlockFileRes.statusCode == 200)
        #expect(delegate.unlockedFileIDs == [delegate.sampleFileID])

        let clearPhotosRes = server.evaluateRawHTTPRequest(
            Data("POST /api/theft/clear HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\n\r\n".utf8)
        )
        #expect(clearPhotosRes.statusCode == 200)
        #expect(delegate.clearedPhotos)

        let clearEventsRes = server.evaluateRawHTTPRequest(
            Data("POST /api/events/clear HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer super-secret-token-1234\r\n\r\n".utf8)
        )
        #expect(clearEventsRes.statusCode == 200)
        #expect(delegate.clearedActivity)
    }

    @Test("Extracts trycloudflare tunnel URL from cloudflared output")
    func extractsTunnelURL() {
        let log = "2026-11-27 INF |  https://gentle-tiger-4821.trycloudflare.com  |"
        #expect(CloudflareTunnelManager.extractTryCloudflareURL(from: log) == "https://gentle-tiger-4821.trycloudflare.com")
    }

    @Test("RemoteTunnelBeacon encrypts and decrypts Anywhere URL using pairing token only")
    func encryptedTunnelBeaconRoundtrip() throws {
        let token = "test-pairing-token-48chars-0123456789abcdef"
        let topic1 = RemoteTunnelBeacon.topicID(forToken: token)
        let topic2 = RemoteTunnelBeacon.topicID(forToken: token)
        #expect(topic1.hasPrefix("applk-"))
        #expect(topic1 == topic2)
        #expect(topic1 != RemoteTunnelBeacon.topicID(forToken: "other-token"))

        let encrypted = try RemoteTunnelBeacon.encrypt(
            remoteURL: "https://emerald-exam-century-automatic.trycloudflare.com",
            token: token,
            timestamp: 1_764_218_000
        )
        #expect(encrypted.hasPrefix("AL1:"))
        #expect(!encrypted.contains("trycloudflare"))

        let decrypted = RemoteTunnelBeacon.decrypt(encrypted, token: token)
        #expect(decrypted?.remote == "https://emerald-exam-century-automatic.trycloudflare.com")
        #expect(decrypted?.ts == 1_764_218_000)

        // Wrong pairing token MUST NOT decrypt
        #expect(RemoteTunnelBeacon.decrypt(encrypted, token: "wrong-token") == nil)
    }
}
