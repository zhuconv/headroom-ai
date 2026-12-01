import Foundation

/// One Google (Antigravity / Gemini) login as `agy` stores it.
public struct GoogleCredential: Equatable, Sendable {
    public let email: String?
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let project: String?

    public init(email: String?, accessToken: String, refreshToken: String?, expiresAt: Date?, project: String?) {
        self.email = email
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.project = project
    }

    public func isExpired(now: Date = Date(), leeway: TimeInterval = 60) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) < leeway
    }
}

/// Reads the credentials the Antigravity CLI (`agy`) already stored, instead of
/// signing Google in a second time.
///
/// `agy` keeps its OAuth login in the macOS keychain under a go-keyring generic
/// password — service `gemini`, account `antigravity`. The secret is a JSON
/// blob in the usual Google shape (`access_token`, `refresh_token`, an expiry,
/// sometimes `email` and a Code Assist `project`). Because the item was written
/// by a different application, the FIRST read prompts for keychain consent;
/// "Always Allow" makes it silent after that.
///
/// The blob is read fresh on every poll rather than copied once: whenever `agy`
/// renews the token in the background, Headroom picks the new one up on its next
/// cycle — which is why Headroom itself never has to refresh, and never has to
/// carry Google's client secret.
public struct GoogleCredentialStore: Sendable {
    public static let service = "gemini"
    public static let account = "antigravity"

    private let read: @Sendable () throws -> Data?

    public init(read: @escaping @Sendable () throws -> Data?) {
        self.read = read
    }

    public static func keychain() -> GoogleCredentialStore {
        let store = KeychainSecretStore(service: service, account: account)
        return GoogleCredentialStore { try store.read() }
    }

    /// Every login the blob describes. The shape `agy` writes is a single
    /// credential object; a wrapper (`{ "accounts": … }`) or a map keyed by
    /// email is accepted too, so a future multi-account layout does not quietly
    /// return nothing.
    public func credentials() throws -> [GoogleCredential] {
        guard let data = try read(), !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        return Self.credentials(from: root)
    }

    static func credentials(from object: Any) -> [GoogleCredential] {
        if let dict = object as? [String: Any] {
            if dict["access_token"] != nil { return [credential(from: dict)].compactMap { $0 } }
            if let nested = dict["accounts"] ?? dict["credentials"] ?? dict["tokens"] {
                return credentials(from: nested)
            }
            // A map keyed by email/id whose values are credential objects.
            return dict.values.flatMap { credentials(from: $0) }
        }
        if let list = object as? [Any] {
            return list.flatMap { credentials(from: $0) }
        }
        return []
    }

    static func credential(from dict: [String: Any]) -> GoogleCredential? {
        guard let token = (dict["access_token"] as? String), !token.isEmpty else { return nil }
        let email = (dict["email"] as? String) ?? (dict["account"] as? String)
        let refresh = dict["refresh_token"] as? String
        let project = (dict["project"] as? String) ?? (dict["project_id"] as? String)
            ?? (dict["cloudaicompanion_project"] as? String)
        return GoogleCredential(
            email: email,
            accessToken: token,
            refreshToken: refresh,
            expiresAt: expiry(from: dict),
            project: project
        )
    }

    /// Google writes the expiry in more than one shape depending on the client.
    /// `expiry_date` is epoch milliseconds (the gemini-cli form); `expires_at`
    /// is seconds or an RFC3339 string; `expiry` is RFC3339. `expires_in` is a
    /// lifetime, not an instant, so it is read relative to now only as a last
    /// resort.
    static func expiry(from dict: [String: Any], now: Date = Date()) -> Date? {
        if let ms = numeric(dict["expiry_date"]) { return Date(timeIntervalSince1970: ms / 1000) }
        if let value = dict["expires_at"] {
            if let secs = numeric(value) { return Date(timeIntervalSince1970: secs) }
            if let text = value as? String, let date = AnthropicUsage.date(text) { return date }
        }
        if let text = dict["expiry"] as? String, let date = AnthropicUsage.date(text) { return date }
        if let lifetime = numeric(dict["expires_in"]) { return now.addingTimeInterval(lifetime) }
        return nil
    }

    private static func numeric(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String { return Double(s) }
        return nil
    }
}
