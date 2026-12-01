import Darwin
import Foundation
import Network

public struct RemoteMonitorStatusSnapshot: Codable, Sendable {
    public struct ItemSummary: Codable, Sendable {
        public let id: UUID
        public let displayName: String
        public let bundleIdentifier: String?
        public let path: String?
        public let mode: String
        public let state: String
        public let isLocked: Bool
        public let isProtected: Bool
        public let isRunningOnMac: Bool
        public let canToggleLock: Bool
        public let isDirectory: Bool

        public init(
            id: UUID = UUID(),
            displayName: String,
            bundleIdentifier: String? = nil,
            path: String? = nil,
            mode: String,
            state: String,
            isLocked: Bool,
            isProtected: Bool = true,
            isRunningOnMac: Bool = false,
            canToggleLock: Bool = true,
            isDirectory: Bool
        ) {
            self.id = id
            self.displayName = displayName
            self.bundleIdentifier = bundleIdentifier
            self.path = path
            self.mode = mode
            self.state = state
            self.isLocked = isLocked
            self.isProtected = isProtected
            self.isRunningOnMac = isRunningOnMac
            self.canToggleLock = canToggleLock
            self.isDirectory = isDirectory
        }
    }

    public let deviceName: String
    public let hardwareID: String
    public let serverTime: Date
    public let localServerUrl: String?
    public let remoteTunnelUrl: String?
    public let totalAppsCount: Int
    public let lockedAppsCount: Int
    public let unlockedAppsCount: Int
    public let lockedFilesCount: Int
    public let unlockedFilesCount: Int
    public let theftPhotoCount: Int
    public let apps: [ItemSummary]
    public let files: [ItemSummary]

    public init(
        deviceName: String,
        hardwareID: String,
        serverTime: Date = Date(),
        localServerUrl: String? = nil,
        remoteTunnelUrl: String? = nil,
        totalAppsCount: Int? = nil,
        lockedAppsCount: Int,
        unlockedAppsCount: Int,
        lockedFilesCount: Int,
        unlockedFilesCount: Int,
        theftPhotoCount: Int,
        apps: [ItemSummary],
        files: [ItemSummary]
    ) {
        self.deviceName = deviceName
        self.hardwareID = hardwareID
        self.serverTime = serverTime
        self.localServerUrl = localServerUrl
        self.remoteTunnelUrl = remoteTunnelUrl
        self.totalAppsCount = totalAppsCount ?? apps.count
        self.lockedAppsCount = lockedAppsCount
        self.unlockedAppsCount = unlockedAppsCount
        self.lockedFilesCount = lockedFilesCount
        self.unlockedFilesCount = unlockedFilesCount
        self.theftPhotoCount = theftPhotoCount
        self.apps = apps
        self.files = files
    }
}

public struct TheftPhotoEntry: Codable, Sendable {
    public let filename: String
    public let createdAt: Date
    public let sizeBytes: Int64
}

public struct RemoteAppLockPayload: Codable, Sendable {
    public let id: UUID?
    public let path: String?
    public let bundleIdentifier: String?
    public let faceImageBase64: String?

    public init(id: UUID? = nil, path: String? = nil, bundleIdentifier: String? = nil, faceImageBase64: String? = nil) {
        self.id = id
        self.path = path
        self.bundleIdentifier = bundleIdentifier
        self.faceImageBase64 = faceImageBase64
    }
}

public struct RemoteUnlockResult: Codable, Sendable {
    public let ok: Bool
    public let statusCode: Int
    public let message: String
    public let similarityScore: Double?

    public init(ok: Bool, statusCode: Int, message: String, similarityScore: Double? = nil) {
        self.ok = ok
        self.statusCode = statusCode
        self.message = message
        self.similarityScore = similarityScore
    }
}

public protocol MobileMonitorDelegate: AnyObject, Sendable {
    func monitorStatusSnapshot() -> RemoteMonitorStatusSnapshot
    func monitorRecentEvents(limit: Int) -> [AuditEvent]
    func monitorTheftDirectory() -> URL
    func monitorAPKFileURL() -> URL?
    func monitorLockAll()
    func monitorRelockItem(id: UUID) -> Bool
    func monitorLockApp(path: String?, bundleIdentifier: String?) -> Bool
    func monitorUnlockApp(id: UUID?, bundleIdentifier: String?, path: String?, faceImageData: Data?) -> RemoteUnlockResult
    func monitorUnlockFile(id: UUID, faceImageData: Data?) -> RemoteUnlockResult
    func monitorClearTheftPhotos() -> Int
    func monitorClearRecentActivity() -> Bool
}

/// Embedded HTTP/REST + Mobile PWA server built on Apple's `Network` framework (`NWListener`).
/// Serves live status for all Mac apps, files, and folders, intruder `theft` photos, audit events,
/// and remote lock/face-verified unlock/clear controls.
public final class MobileMonitorServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.applock.mobile.server", qos: .userInitiated)
    private var token: String
    private weak var delegate: MobileMonitorDelegate?
    public private(set) var activePort: UInt16 = 0
    private static let maxBodyBytes = 5 * 1024 * 1024 // 5 MiB for mobile selfie face uploads

    public init(token: String, delegate: MobileMonitorDelegate) {
        self.token = token
        self.delegate = delegate
    }

    public func updateToken(_ newToken: String) {
        lock.withLock {
            token = newToken
        }
    }

    public func start(preferredPort: UInt16 = 8745) throws -> UInt16 {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port = preferredPort == 0
            ? .any
            : (NWEndpoint.Port(rawValue: preferredPort) ?? .any)

        let createdListener = try NWListener(using: params, on: nwPort)
        let semaphore = DispatchSemaphore(value: 0)
        var startError: Error?

        createdListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let assigned = createdListener.port?.rawValue {
                    self?.lock.withLock { self?.activePort = assigned }
                }
                semaphore.signal()
            case .failed(let err):
                startError = err
                semaphore.signal()
            default:
                break
            }
        }

        createdListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        lock.withLock { listener = createdListener }
        createdListener.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + 3.0)

        if let startError {
            if preferredPort != 0 {
                return try start(preferredPort: 0)
            }
            throw AppLockError.ioFailure("Failed to start Mobile Monitor server: \(startError.localizedDescription)")
        }
        return lock.withLock { activePort }
    }

    public func stop() {
        let current = lock.withLock { () -> NWListener? in
            let l = listener
            listener = nil
            activePort = 0
            return l
        }
        current?.cancel()
    }

    public static func localLANIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferred: String?
        var fallback: String?

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            guard addrFamily == UInt8(AF_INET) else { continue }
            let flags = Int32(interface.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }

            let name = String(cString: interface.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(
                interface.ifa_addr,
                socklen_t(interface.ifa_addr.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            if name == "en0" {
                preferred = ip
            } else if fallback == nil {
                fallback = ip
            }
        }
        return preferred ?? fallback
    }

    // MARK: - Connection & HTTP Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let headerRange = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<headerRange.lowerBound]
                if let parsed = self.parseRequestHeader(headerData, body: Data()) {
                    let contentLength = min(Self.maxBodyBytes, max(0, Int(parsed.headers["content-length"] ?? "0") ?? 0))
                    let bodyStart = headerRange.upperBound
                    let availableBodyCount = accumulated.count - bodyStart
                    if availableBodyCount >= contentLength {
                        let bodyData = contentLength > 0
                            ? Data(accumulated[bodyStart..<(bodyStart + contentLength)])
                            : Data()
                        let finalReq = ParsedRequest(
                            method: parsed.method,
                            path: parsed.path,
                            queryItems: parsed.queryItems,
                            headers: parsed.headers,
                            body: bodyData
                        )
                        let response = self.routeRequest(finalReq)
                        self.sendResponse(response, on: connection)
                        return
                    }
                } else {
                    self.sendResponse(.json(status: 400, body: ["error": "Malformed HTTP request"]), on: connection)
                    return
                }
            }

            if isComplete || error != nil || accumulated.count > (Self.maxBodyBytes + 65536) {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: accumulated)
        }
    }

    public func evaluateRawHTTPRequest(_ rawHTTP: Data) -> (statusCode: Int, headers: String, body: Data) {
        let resp: HTTPResponse
        if let range = rawHTTP.range(of: Data("\r\n\r\n".utf8)) {
            let headerSlice = rawHTTP[..<range.lowerBound]
            let bodySlice = Data(rawHTTP[range.upperBound...])
            if let request = parseRequestHeader(headerSlice, body: bodySlice) {
                resp = routeRequest(request)
            } else {
                resp = .json(status: 400, body: ["error": "Malformed HTTP request"])
            }
        } else if let request = parseRequestHeader(rawHTTP, body: Data()) {
            resp = routeRequest(request)
        } else {
            resp = .json(status: 400, body: ["error": "Malformed HTTP request"])
        }
        return (resp.status, formatHeaders(for: resp), resp.body)
    }

    private func formatHeaders(for response: HTTPResponse) -> String {
        var extra = ""
        for (k, v) in response.extraHeaders {
            extra += "\(k): \(v)\r\n"
        }
        return """
        HTTP/1.1 \(response.status) \(response.statusText)\r
        Content-Type: \(response.contentType)\r
        Content-Length: \(response.body.count)\r
        \(extra)Cache-Control: no-store\r
        Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        Access-Control-Allow-Headers: Authorization, Content-Type\r
        Connection: close\r
        \r\n
        """
    }

    private struct ParsedRequest {
        let method: String
        let path: String
        let queryItems: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private func parseRequestHeader(_ data: Data, body: Data) -> ParsedRequest? {
        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        let components = URLComponents(string: "http://localhost" + (rawTarget.hasPrefix("/") ? rawTarget : "/\(rawTarget)"))
        let path = components?.path ?? "/"
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value {
                query[item.name] = value
            }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }
        return ParsedRequest(method: method, path: path, queryItems: query, headers: headers, body: body)
    }

    private func isAuthorized(_ req: ParsedRequest) -> Bool {
        let expected = lock.withLock { token }
        guard !expected.isEmpty else { return false }

        if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            let provided = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            if constantTimeEquals(provided, expected) {
                return true
            }
        }
        if let queryToken = req.queryItems["token"], constantTimeEquals(queryToken, expected) {
            return true
        }
        return false
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= (aBytes[i] ^ bBytes[i])
        }
        return diff == 0
    }

    private struct HTTPResponse {
        let status: Int
        let statusText: String
        let contentType: String
        let extraHeaders: [String: String]
        let body: Data

        init(status: Int, statusText: String, contentType: String, extraHeaders: [String: String] = [:], body: Data) {
            self.status = status
            self.statusText = statusText
            self.contentType = contentType
            self.extraHeaders = extraHeaders
            self.body = body
        }

        static func json(status: Int = 200, encodable: some Encodable) -> HTTPResponse {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = (try? encoder.encode(encodable)) ?? Data("{}".utf8)
            return HTTPResponse(status: status, statusText: reason(status), contentType: "application/json; charset=utf-8", body: data)
        }

        static func json(status: Int = 200, body: [String: Any]) -> HTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
            return HTTPResponse(status: status, statusText: reason(status), contentType: "application/json; charset=utf-8", body: data)
        }

        static func html(_ html: String) -> HTTPResponse {
            HTTPResponse(status: 200, statusText: "OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8))
        }

        static func reason(_ code: Int) -> String {
            switch code {
            case 200: return "OK"
            case 204: return "No Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            default: return "Error"
            }
        }
    }

    private func routeRequest(_ req: ParsedRequest) -> HTTPResponse {
        if req.method == "OPTIONS" {
            return HTTPResponse(status: 204, statusText: "No Content", contentType: "text/plain", body: Data())
        }

        if req.path == "/api/health" {
            return .json(body: ["ok": true, "app": "AppLock"])
        }

        if req.path == "/manifest.webmanifest" {
            let manifestJSON = """
            {"name":"AppLock Mobile Monitor","short_name":"AppLock","start_url":"/","display":"standalone","background_color":"#0b1220","theme_color":"#1d4ed8"}
            """
            return HTTPResponse(status: 200, statusText: "OK", contentType: "application/manifest+json", body: Data(manifestJSON.utf8))
        }

        if req.path == "/" || req.path == "/index.html" {
            return .html(Self.mobileWebAppHTML())
        }

        if req.method == "GET" && (req.path == "/download/AppLockMonitor.apk" || req.path == "/apk") {
            guard let apkURL = delegate?.monitorAPKFileURL(),
                  let apkData = try? Data(contentsOf: apkURL)
            else {
                return .json(status: 404, body: ["error": "AppLockMonitor.apk is not bundled yet."])
            }
            return HTTPResponse(
                status: 200,
                statusText: "OK",
                contentType: "application/vnd.android.package-archive",
                extraHeaders: ["Content-Disposition": "attachment; filename=\"AppLockMonitor.apk\""],
                body: apkData
            )
        }

        guard isAuthorized(req) else {
            return .json(status: 401, body: ["error": "Unauthorized. Missing or invalid pairing token."])
        }

        guard let delegate else {
            return .json(status: 500, body: ["error": "Monitor delegate unavailable"])
        }

        if req.method == "GET" && req.path == "/api/status" {
            return .json(encodable: delegate.monitorStatusSnapshot())
        }

        if req.method == "GET" && req.path == "/api/events" {
            return .json(encodable: delegate.monitorRecentEvents(limit: 50))
        }

        if req.method == "POST" && req.path == "/api/events/clear" {
            let ok = delegate.monitorClearRecentActivity()
            return .json(status: ok ? 200 : 500, body: ["cleared": ok])
        }

        if req.method == "GET" && req.path == "/api/theft" {
            return .json(encodable: listTheftPhotos(in: delegate.monitorTheftDirectory()))
        }

        if req.method == "POST" && req.path == "/api/theft/clear" {
            let deletedCount = delegate.monitorClearTheftPhotos()
            return .json(status: 200, body: ["cleared": true, "deletedCount": deletedCount])
        }

        if req.method == "GET" && req.path.hasPrefix("/api/theft/photo/") {
            let rawName = String(req.path.dropFirst("/api/theft/photo/".count))
            let decodedName = rawName.removingPercentEncoding ?? rawName
            guard
                !decodedName.isEmpty,
                !decodedName.contains("/"),
                !decodedName.contains(".."),
                decodedName.lowercased().hasSuffix(".jpg")
            else {
                return .json(status: 400, body: ["error": "Invalid photo filename"])
            }
            let fileURL = delegate.monitorTheftDirectory().appendingPathComponent(decodedName)
            guard let data = try? Data(contentsOf: fileURL) else {
                return .json(status: 404, body: ["error": "Photo not found"])
            }
            return HTTPResponse(status: 200, statusText: "OK", contentType: "image/jpeg", body: data)
        }

        if req.method == "POST" && req.path == "/api/lock-all" {
            delegate.monitorLockAll()
            return .json(encodable: delegate.monitorStatusSnapshot())
        }

        if req.method == "POST" && req.path == "/api/app/lock" {
            let payload = try? JSONDecoder().decode(RemoteAppLockPayload.self, from: req.body)
            let ok = delegate.monitorLockApp(path: payload?.path, bundleIdentifier: payload?.bundleIdentifier)
            return .json(status: ok ? 200 : 400, body: ["ok": ok])
        }

        if req.method == "POST" && req.path == "/api/app/unlock" {
            let payload = try? JSONDecoder().decode(RemoteAppLockPayload.self, from: req.body)
            let faceData = payload?.faceImageBase64.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
            let result = delegate.monitorUnlockApp(
                id: payload?.id,
                bundleIdentifier: payload?.bundleIdentifier,
                path: payload?.path,
                faceImageData: faceData
            )
            return .json(status: result.statusCode, encodable: result)
        }

        if req.method == "POST" && req.path.hasPrefix("/api/file/unlock/") {
            let rawID = String(req.path.dropFirst("/api/file/unlock/".count))
            guard let uuid = UUID(uuidString: rawID) else {
                return .json(status: 400, body: ["error": "Invalid file/folder UUID"])
            }
            let payload = try? JSONDecoder().decode(RemoteAppLockPayload.self, from: req.body)
            let faceData = payload?.faceImageBase64.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
            let result = delegate.monitorUnlockFile(id: uuid, faceImageData: faceData)
            return .json(status: result.statusCode, encodable: result)
        }

        if req.method == "POST" && (req.path.hasPrefix("/api/file/lock/") || req.path.hasPrefix("/api/relock/")) {
            let prefix = req.path.hasPrefix("/api/file/lock/") ? "/api/file/lock/" : "/api/relock/"
            let rawID = String(req.path.dropFirst(prefix.count))
            guard let uuid = UUID(uuidString: rawID) else {
                return .json(status: 400, body: ["error": "Invalid item UUID"])
            }
            let ok = delegate.monitorRelockItem(id: uuid)
            return .json(status: ok ? 200 : 404, body: ["locked": ok])
        }

        return .json(status: 404, body: ["error": "Not found"])
    }

    private func listTheftPhotos(in dir: URL) -> [TheftPhotoEntry] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return files
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .compactMap { url in
                let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let date = vals?.creationDate ?? vals?.contentModificationDate ?? Date()
                let size = Int64(vals?.fileSize ?? 0)
                return TheftPhotoEntry(filename: url.lastPathComponent, createdAt: date, sizeBytes: size)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private func sendResponse(_ response: HTTPResponse, on connection: NWConnection) {
        let headers = formatHeaders(for: response)
        var payload = Data(headers.utf8)
        payload.append(response.body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Responsive Installable Mobile Web App (PWA)

    private static func mobileWebAppHTML() -> String {
        """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
          <meta name="theme-color" content="#0f172a" />
          <link rel="manifest" href="/manifest.webmanifest" />
          <title>AppLock Mobile Controller</title>
          <style>
            :root { color-scheme: dark; }
            html, body { margin:0; padding:0; overflow-x:hidden; font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif; background:#0b1220; color:#e2e8f0; -webkit-tap-highlight-color:transparent; }
            .wrap { max-width:720px; margin:0 auto; padding:max(14px, env(safe-area-inset-top)) max(14px, env(safe-area-inset-right)) max(24px, env(safe-area-inset-bottom)) max(14px, env(safe-area-inset-left)); box-sizing:border-box; }
            .top { display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:10px; margin-bottom:12px; }
            .title { font-size:clamp(18px, 4.5vw, 22px); font-weight:700; }
            .sub { font-size:12px; color:#94a3b8; overflow-wrap:anywhere; }
            .btn { border:0; border-radius:10px; padding:10px 14px; min-height:42px; font-weight:600; cursor:pointer; font-size:12px; touch-action:manipulation; }
            .btn-red { background:#dc2626; color:#fff; width:100%; font-size:14px; padding:13px; min-height:46px; margin-bottom:14px; }
            .btn-blue { background:#2563eb; color:#fff; }
            .btn-green { background:#16a34a; color:#fff; }
            .btn-slate { background:#1e293b; color:#cbd5e1; }
            .tabs { display:flex; gap:6px; margin-bottom:14px; overflow-x:auto; scrollbar-width:none; position:sticky; top:0; background:#0b1220; padding:6px 0; z-index:20; }
            .tabs::-webkit-scrollbar { display:none; }
            .tab { flex:1 0 auto; min-height:42px; background:#111c33; color:#94a3b8; border:1px solid #1e293b; border-radius:10px; padding:9px 10px; font-size:12px; font-weight:600; cursor:pointer; white-space:nowrap; touch-action:manipulation; }
            .tab.active { background:#2563eb; color:#fff; border-color:#2563eb; }
            .grid { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); gap:10px; margin-bottom:14px; }
            @media (min-width:600px) { .grid { grid-template-columns:repeat(4,minmax(0,1fr)); } }
            .card { background:#111c33; border:1px solid #1e293b; border-radius:14px; padding:12px; min-width:0; }
            .metric { font-size:22px; font-weight:700; }
            .section-head { display:flex; align-items:center; justify-content:space-between; gap:8px; margin:12px 0 10px; }
            .section-head h2 { font-size:15px; color:#93c5fd; margin:0; }
            .row { display:flex; align-items:center; justify-content:space-between; gap:10px; background:#111c33; border:1px solid #1e293b; border-radius:12px; padding:10px 12px; margin-bottom:8px; }
            .row > div:first-child { flex:1; min-width:0; }
            .row > div:first-child > div:first-child { overflow-wrap:anywhere; }
            .badge { font-size:11px; padding:3px 8px; border-radius:999px; font-weight:600; display:inline-block; margin-top:4px; }
            .b-lock { background:rgba(34,197,94,.18); color:#4ade80; }
            .b-open { background:rgba(249,115,22,.22); color:#fb923c; }
            .photos { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); gap:10px; }
            @media (max-width:360px) { .photos { grid-template-columns:1fr; } }
            .photo-card { background:#111c33; border:1px solid #7f1d1d; border-radius:12px; overflow:hidden; }
            .photo-card img { width:100%; height:140px; object-fit:cover; display:block; }
            .photo-meta { padding:8px; font-size:11px; color:#cbd5e1; word-break:break-all; }
            input { width:100%; box-sizing:border-box; padding:11px 12px; min-height:44px; font-size:15px; border-radius:10px; border:1px solid #334155; background:#0f172a; color:#fff; margin-bottom:10px; }
            .modal { position:fixed; inset:0; background:rgba(0,0,0,.78); display:none; align-items:center; justify-content:center; padding:16px; z-index:99; }
            .modal-card { background:#111c33; border:1px solid #334155; border-radius:16px; padding:18px; width:100%; max-width:420px; max-height:90dvh; overflow-y:auto; }
            video { width:100%; max-height:52dvh; object-fit:cover; border-radius:12px; background:#000; transform:scaleX(-1); }
          </style>
        </head>
        <body>
        <div class="wrap">
          <div class="top">
            <div>
              <div class="title">AppLock Mobile Controller</div>
              <div id="macInfo" class="sub">Connecting...</div>
            </div>
            <button class="btn btn-blue" onclick="refreshAll()">Refresh</button>
          </div>
          <div style="margin-bottom:12px;">
            <a href="/download/AppLockMonitor.apk" style="display:inline-block;background:#1e293b;color:#93c5fd;text-decoration:none;padding:8px 12px;border-radius:10px;font-size:12px;font-weight:600;">Download Android APK (AppLockMonitor.apk)</a>
          </div>

          <div id="authBox" class="card" style="display:none;margin-bottom:16px;">
            <div style="font-weight:600;margin-bottom:8px;">Enter Pairing Token</div>
            <input id="tokenInput" placeholder="Paste token from Mac AppLock" />
            <button class="btn btn-blue" onclick="saveToken()">Connect</button>
          </div>

          <div id="mainUI" style="display:none;">
            <button class="btn btn-red" onclick="lockAll()">LOCK ALL RUNNING APPS &amp; FILES NOW</button>
            <div class="grid">
              <div class="card"><div class="sub">Locked Apps</div><div id="mApps" class="metric">0</div></div>
              <div class="card"><div class="sub">Locked Files/Folders</div><div id="mFiles" class="metric">0</div></div>
              <div class="card"><div class="sub">Unlocked on Mac</div><div id="mOpen" class="metric" style="color:#fb923c;">0</div></div>
              <div class="card"><div class="sub">Theft Photos</div><div id="mTheft" class="metric" style="color:#f87171;">0</div></div>
            </div>

            <div class="tabs">
              <button class="tab active" id="tabApps" onclick="setTab('apps')">All Mac Apps</button>
              <button class="tab" id="tabFiles" onclick="setTab('files')">Files &amp; Folders</button>
              <button class="tab" id="tabTheft" onclick="setTab('theft')">Theft Photos</button>
              <button class="tab" id="tabEvents" onclick="setTab('events')">Activity</button>
            </div>

            <div id="paneApps">
              <input id="appSearch" placeholder="Search Mac apps..." oninput="renderApps()" />
              <div id="appsList"></div>
            </div>

            <div id="paneFiles" style="display:none;">
              <div class="section-head"><h2>Encrypted Files &amp; Folders</h2></div>
              <div id="filesList"></div>
            </div>

            <div id="paneTheft" style="display:none;">
              <div class="section-head">
                <h2>Intruder / Theft Photos</h2>
                <button class="btn btn-slate" onclick="clearTheft()">Clear Photos</button>
              </div>
              <div id="theftList" class="photos"></div>
            </div>

            <div id="paneEvents" style="display:none;">
              <div class="section-head">
                <h2>Recent Activity</h2>
                <button class="btn btn-slate" onclick="clearEvents()">Clear Activity</button>
              </div>
              <div id="eventsList"></div>
            </div>
          </div>
        </div>

        <div id="faceModal" class="modal">
          <div class="modal-card">
            <div id="faceTitle" style="font-weight:700;font-size:16px;margin-bottom:6px;">AppLock Face Recognition</div>
            <div id="faceSub" class="sub" style="margin-bottom:12px;">Independent of phone lock — matches your registered AppLock face even if friends or family are in view.</div>
            <video id="faceVideo" autoplay playsinline muted style="display:none;margin-bottom:12px;"></video>
            <input id="faceFileFallback" type="file" accept="image/*" capture="user" style="display:none;" onchange="handleFileSelfie(event)" />
            <div id="faceError" class="sub" style="color:#f87171;margin-bottom:10px;"></div>
            <div style="display:flex;gap:8px;">
              <button id="btnVerifyFace" class="btn btn-blue" style="flex:1;padding:11px;" onclick="captureAndSendFace()">Verify Face &amp; Unlock</button>
              <button class="btn btn-slate" style="padding:11px;" onclick="closeFaceModal()">Cancel</button>
            </div>
          </div>
        </div>

        <script>
          let activeTab = 'apps';
          let latestStatus = null;
          let pendingUnlockAction = null;
          let mediaStream = null;
          const params = new URLSearchParams(location.search);
          if (params.get('token')) {
            localStorage.setItem('applock_token', params.get('token'));
            history.replaceState({}, '', '/');
          }
          function getToken() { return localStorage.getItem('applock_token') || ''; }
          function saveToken() {
            const v = document.getElementById('tokenInput').value.trim();
            if (v) { localStorage.setItem('applock_token', v); refreshAll(); }
          }
          function setTab(name) {
            activeTab = name;
            ['Apps','Files','Theft','Events'].forEach(k => {
              document.getElementById('pane' + k).style.display = (k.toLowerCase() === name) ? 'block' : 'none';
              document.getElementById('tab' + k).classList.toggle('active', k.toLowerCase() === name);
            });
          }
          async function api(path, opts={}) {
            const t = getToken();
            const headers = Object.assign({}, opts.headers || {}, { 'Authorization': 'Bearer ' + t });
            const res = await fetch(path, Object.assign({}, opts, { headers }));
            if (res.status === 401) {
              document.getElementById('authBox').style.display = 'block';
              document.getElementById('mainUI').style.display = 'none';
              throw new Error('Unauthorized');
            }
            const data = await res.json();
            if (!res.ok) {
              throw new Error(data.message || data.error || ('HTTP ' + res.status));
            }
            document.getElementById('authBox').style.display = 'none';
            document.getElementById('mainUI').style.display = 'block';
            return data;
          }
          async function lockAll() { await api('/api/lock-all', { method: 'POST' }); refreshAll(); }
          async function lockApp(path, bundleId) {
            await api('/api/app/lock', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ path, bundleIdentifier: bundleId }) });
            refreshAll();
          }
          function promptUnlockApp(id, bundleId, path, name) {
            openFaceModal('Unlock ' + name, async (b64) => {
              await api('/api/app/unlock', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ id, bundleIdentifier: bundleId, path, faceImageBase64: b64 }) });
            });
          }
          async function lockFile(id) { await api('/api/file/lock/' + id, { method: 'POST' }); refreshAll(); }
          function promptUnlockFile(id, name) {
            openFaceModal('Unlock ' + name, async (b64) => {
              await api('/api/file/unlock/' + id, { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({ faceImageBase64: b64 }) });
            });
          }
          async function openFaceModal(title, onSubmit) {
            pendingUnlockAction = onSubmit;
            document.getElementById('faceTitle').textContent = title;
            document.getElementById('faceError').textContent = '';
            document.getElementById('faceModal').style.display = 'flex';
            const vid = document.getElementById('faceVideo');
            const fileIn = document.getElementById('faceFileFallback');
            if (navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
              try {
                mediaStream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'user' } });
                vid.srcObject = mediaStream;
                vid.style.display = 'block';
                fileIn.style.display = 'none';
                return;
              } catch (e) {}
            }
            vid.style.display = 'none';
            fileIn.style.display = 'block';
          }
          function closeFaceModal() {
            document.getElementById('faceModal').style.display = 'none';
            if (mediaStream) { mediaStream.getTracks().forEach(t => t.stop()); mediaStream = null; }
            pendingUnlockAction = null;
          }
          async function captureAndSendFace() {
            const vid = document.getElementById('faceVideo');
            if (mediaStream && vid.videoWidth > 0) {
              const canvas = document.createElement('canvas');
              const scale = Math.min(1, 960 / vid.videoWidth);
              canvas.width = Math.round(vid.videoWidth * scale);
              canvas.height = Math.round(vid.videoHeight * scale);
              canvas.getContext('2d').drawImage(vid, 0, 0, canvas.width, canvas.height);
              const b64 = canvas.toDataURL('image/jpeg', 0.88).split(',')[1];
              await submitFace(b64);
            } else {
              document.getElementById('faceFileFallback').click();
            }
          }
          function handleFileSelfie(evt) {
            const file = evt.target.files[0];
            if (!file) return;
            const reader = new FileReader();
            reader.onload = async () => {
              const b64 = String(reader.result).split(',')[1];
              await submitFace(b64);
            };
            reader.readAsDataURL(file);
          }
          async function submitFace(b64) {
            if (!pendingUnlockAction) return;
            document.getElementById('faceError').textContent = 'Verifying face with Mac...';
            try {
              await pendingUnlockAction(b64);
              closeFaceModal();
              refreshAll();
            } catch (err) {
              document.getElementById('faceError').textContent = err.message;
              refreshAll();
            }
          }
          async function clearTheft() { if (confirm('Delete all theft photos?')) { await api('/api/theft/clear', { method:'POST' }); refreshAll(); } }
          async function clearEvents() { if (confirm('Clear recent activity log?')) { await api('/api/events/clear', { method:'POST' }); refreshAll(); } }
          function renderApps() {
            if (!latestStatus) return;
            const q = (document.getElementById('appSearch').value || '').toLowerCase();
            const list = latestStatus.apps.filter(a => a.displayName.toLowerCase().includes(q));
            document.getElementById('appsList').innerHTML = list.length ? list.map(a => {
              const openTag = a.isRunningOnMac ? ' • Open on Mac' : '';
              const badge = a.isLocked ? '<span class="badge b-lock">Locked</span>' : `<span class="badge b-open">Unlocked${openTag}</span>`;
              let actionBtn = '';
              if (a.canToggleLock) {
                actionBtn = a.isLocked
                  ? `<button class="btn btn-blue" onclick='promptUnlockApp(${JSON.stringify(a.id)}, ${JSON.stringify(a.bundleIdentifier)}, ${JSON.stringify(a.path)}, ${JSON.stringify(a.displayName)})'>Unlock (Face)</button>`
                  : `<button class="btn btn-red" style="width:auto;margin:0;padding:8px 13px;" onclick='lockApp(${JSON.stringify(a.path)}, ${JSON.stringify(a.bundleIdentifier)})'>Lock</button>`;
              }
              return `<div class="row"><div><div style="font-weight:600;">${a.displayName}</div><div class="sub">${a.mode}</div>${badge}</div>${actionBtn}</div>`;
            }).join('') : '<div class="sub">No Mac apps found.</div>';
          }
          async function refreshAll() {
            if (!getToken()) {
              document.getElementById('authBox').style.display = 'block';
              document.getElementById('macInfo').textContent = 'Pairing token required';
              return;
            }
            try {
              const [st, theft, ev] = await Promise.all([api('/api/status'), api('/api/theft'), api('/api/events')]);
              latestStatus = st;
              document.getElementById('macInfo').textContent = st.deviceName + ' • Mac ' + st.hardwareID;
              document.getElementById('mApps').textContent = st.lockedAppsCount;
              document.getElementById('mFiles').textContent = st.lockedFilesCount;
              document.getElementById('mOpen').textContent = st.unlockedAppsCount + st.unlockedFilesCount;
              document.getElementById('mTheft').textContent = st.theftPhotoCount;

              renderApps();

              document.getElementById('filesList').innerHTML = st.files.length ? st.files.map(f => {
                const badge = f.isLocked ? '<span class="badge b-lock">Locked</span>' : '<span class="badge b-open">Unlocked on Mac</span>';
                const btn = f.isLocked
                  ? `<button class="btn btn-blue" onclick='promptUnlockFile(${JSON.stringify(f.id)}, ${JSON.stringify(f.displayName)})'>Unlock (Face)</button>`
                  : `<button class="btn btn-red" style="width:auto;margin:0;padding:8px 13px;" onclick="lockFile('${f.id}')">Lock</button>`;
                return `<div class="row"><div><div style="font-weight:600;">${f.isDirectory ? '[Folder] ' : '[File] '}${f.displayName}</div><div class="sub">${f.mode}</div>${badge}</div>${btn}</div>`;
              }).join('') : '<div class="sub">No encrypted files or folders yet.</div>';

              const t = encodeURIComponent(getToken());
              document.getElementById('theftList').innerHTML = theft.length ? theft.map(p =>
                `<div class="photo-card"><a href="/api/theft/photo/${encodeURIComponent(p.filename)}?token=${t}" target="_blank"><img src="/api/theft/photo/${encodeURIComponent(p.filename)}?token=${t}" /></a><div class="photo-meta">${p.filename}</div></div>`
              ).join('') : '<div class="sub">No intruder photos recorded.</div>';

              document.getElementById('eventsList').innerHTML = ev.length ? ev.slice(0,25).map(e =>
                `<div class="row"><div><div style="font-size:13px;">${e.detail}</div><div class="sub">${new Date(e.timestamp).toLocaleString()}</div></div></div>`
              ).join('') : '<div class="sub">No activity recorded.</div>';
            } catch (err) {
              document.getElementById('macInfo').textContent = 'Connection error: ' + err.message;
            }
          }
          refreshAll();
          setInterval(refreshAll, 2500);
        </script>
        </body>
        </html>
        """
    }
}
