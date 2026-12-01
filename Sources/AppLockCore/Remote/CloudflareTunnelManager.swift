import Foundation

/// Launches an optional Cloudflare Quick Tunnel (`cloudflared`) to expose the local Mobile Monitor Server
/// over HTTPS so the owner can monitor & lock their Mac remotely from mobile data anywhere.
public final class CloudflareTunnelManager: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    public private(set) var tunnelURL: String?

    public init() {}

    public static func locateCloudflaredBinary() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
            "/usr/bin/cloudflared"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public func start(
        localPort: UInt16,
        namedToken: String? = nil,
        namedURL: String? = nil,
        onURL: @escaping @Sendable (String) -> Void,
        onStopped: @escaping @Sendable (String?) -> Void
    ) throws {
        stop()
        guard let binaryURL = Self.locateCloudflaredBinary() else {
            throw AppLockError.ioFailure("cloudflared is not installed. Install with: brew install cloudflared")
        }

        let proc = Process()
        proc.executableURL = binaryURL
        let trimmedToken = namedToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedNamedURL = namedURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedToken.isEmpty {
            proc.arguments = ["tunnel", "--protocol", "http2", "--no-autoupdate", "run", "--token", trimmedToken]
        } else {
            proc.arguments = ["tunnel", "--protocol", "http2", "--url", "http://127.0.0.1:\(localPort)", "--no-autoupdate"]
        }

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        let logState = TunnelLogState()
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            logState.append(text)
            if let foundURL = Self.extractTryCloudflareURL(from: text) {
                self?.lock.withLock { self?.tunnelURL = foundURL }
                onURL(foundURL)
            } else if !trimmedToken.isEmpty && !trimmedNamedURL.isEmpty
                        && (text.contains("Registered tunnel connection") || text.contains("Connection registered")) {
                let normalized = trimmedNamedURL.hasSuffix("/") ? String(trimmedNamedURL.dropLast()) : trimmedNamedURL
                self?.lock.withLock { self?.tunnelURL = normalized }
                onURL(normalized)
            }
        }

        proc.terminationHandler = { [weak self] finished in
            handle.readabilityHandler = nil
            self?.lock.withLock {
                if self?.process === finished {
                    self?.process = nil
                    self?.tunnelURL = nil
                }
            }
            let errText: String?
            if logState.sawRateLimit429 {
                errText = "Cloudflare quick tunnel rate-limited (429). Waiting before retry..."
            } else if finished.terminationStatus == 0 {
                errText = nil
            } else {
                errText = "Tunnel stopped (exit \(finished.terminationStatus))"
            }
            onStopped(errText)
        }

        lock.withLock { process = proc }
        try proc.run()
    }

    public func stop() {
        let active = lock.withLock { () -> Process? in
            let p = process
            process = nil
            tunnelURL = nil
            return p
        }
        if let active, active.isRunning {
            active.terminate()
        }
    }

    public static func extractTryCloudflareURL(from logText: String) -> String? {
        let pattern = #"https://[A-Za-z0-9-]+\.trycloudflare\.com"#
        guard let range = logText.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        return String(logText[range])
    }

    deinit {
        stop()
    }
}

private final class TunnelLogState: @unchecked Sendable {
    private let lock = NSLock()
    private var rateLimited429 = false

    var sawRateLimit429: Bool {
        lock.withLock { rateLimited429 }
    }

    func append(_ chunk: String) {
        if chunk.contains("status 429") || chunk.contains("Too Many Requests") {
            lock.withLock { rateLimited429 = true }
        }
    }
}
