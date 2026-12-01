import CryptoKit
import Foundation

/// Publishes the Mac's active Cloudflare Anywhere HTTPS URL encrypted end-to-end with AES-256-GCM
/// derived from the shared `mobileAccessToken`, so a paired phone away on mobile data can automatically
/// discover the new tunnel URL if the Mac restarts or reconnects without re-scanning a QR code.
public enum RemoteTunnelBeacon {
    public struct Payload: Codable, Sendable {
        public let remote: String
        public let ts: Int64
    }

    public static func topicID(forToken token: String) -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data("applock-beacon-topic-v1:\(trimmed)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "applk-\(hex.prefix(32))"
    }

    public static func symmetricKey(forToken token: String) -> SymmetricKey {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data("applock-beacon-key-v1:\(trimmed)".utf8))
        return SymmetricKey(data: Data(digest))
    }

    public static func encrypt(remoteURL: String, token: String, timestamp: Int64 = Int64(Date().timeIntervalSince1970)) throws -> String {
        let payload = Payload(remote: remoteURL, ts: timestamp)
        let jsonData = try JSONEncoder().encode(payload)
        let key = symmetricKey(forToken: token)
        let sealed = try AES.GCM.seal(jsonData, using: key)
        guard let combined = sealed.combined else {
            throw AppLockError.ioFailure("Failed to serialize encrypted beacon payload")
        }
        return "AL1:" + combined.base64EncodedString()
    }

    public static func decrypt(_ message: String, token: String) -> Payload? {
        guard message.hasPrefix("AL1:") else { return nil }
        let b64 = String(message.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let combined = Data(base64Encoded: b64) else { return nil }
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: combined)
            let plaintext = try AES.GCM.open(sealedBox, using: symmetricKey(forToken: token))
            return try JSONDecoder().decode(Payload.self, from: plaintext)
        } catch {
            return nil
        }
    }

    public static func publish(remoteURL: String, token: String) async -> Bool {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty, trimmedURL.hasPrefix("https://") else { return false }

        guard let encryptedBody = try? encrypt(remoteURL: trimmedURL, token: trimmedToken),
              let url = URL(string: "https://ntfy.sh/\(topicID(forToken: trimmedToken))")
        else {
            return false
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.httpBody = Data(encryptedBody.utf8)
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("AppLock", forHTTPHeaderField: "Title")

        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse {
                return (200...299).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }
}
