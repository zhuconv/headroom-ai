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
/// `agy` keeps its OAuth login in the macOS login keychain under a go-keyring
/// generic password — service `gemini`, account `antigravity`. The stored
/// secret is NOT bare JSON: go-keyring wraps it as the literal ASCII prefix
/// `go-keyring-base64:` followed by Base64 of a UTF-8 JSON object (agy's
/// `StoredToken`). That object nests the OAuth token under a singular `token`
/// key and keeps the signed-in address in `id_token_email`:
///
///     { "token": { "access_token": …, "refresh_token": …,
///                  "expiry": "2026-12-01T15:24:01.138095-06:00" },
///       "auth_method": "consumer", "id_token_email": "you@gmail.com" }
///
/// (A file fallback at `~/.gemini/antigravity-cli/antigravity-oauth-token` holds
/// the same JSON without the Base64 envelope, used when the keychain is locked;
/// the raw-bytes path below reads that too.)
///
/// Because the item was written by a different application, the FIRST read
/// prompts for keychain consent; "Always Allow" makes it silent after that. The
/// blob is read fresh on every poll, so whenever `agy` renews the token in the
/// background Headroom picks the new one up on its next cycle — which is why
/// Headroom itself never has to refresh, and never has to carry Google's secret.
public struct GoogleCredentialStore: Sendable {
    public static let service = "gemini"
    public static let account = "antigravity"
    static let keyringPrefix = "go-keyring-base64:"

    private let read: @Sendable () throws -> Data?

    public init(read: @escaping @Sendable () throws -> Data?) {
        self.read = read
    }

    public static func keychain() -> GoogleCredentialStore {
        let store = KeychainSecretStore(service: service, account: account)
        return GoogleCredentialStore { try store.read() }
    }

    /// Every login the blob describes. `agy` stores exactly one (a new sign-in
    /// overwrites it), but a wrapper (`{ "accounts": … }`) or a map keyed by
    /// email is accepted too, so a future multi-account layout does not quietly
    /// return nothing.
    public func credentials() throws -> [GoogleCredential] {
        guard let data = try read(), !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: Self.unwrap(data))
        else { return [] }
        return Self.credentials(from: root)
    }

    /// Strips go-keyring's `go-keyring-base64:` envelope and Base64-decodes to
    /// the underlying JSON. Raw bytes (the file fallback, or a plain-JSON test
    /// fixture) are returned unchanged.
    static func unwrap(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            text.hasPrefix(keyringPrefix)
        else { return data }
        let base64 = String(text.dropFirst(keyringPrefix.count))
        return Data(base64Encoded: base64) ?? data
    }

    static func credentials(from object: Any) -> [GoogleCredential] {
        if let dict = object as? [String: Any] {
            // A single StoredToken: the OAuth fields live under `token`, but a
            // flat object (`access_token` at the root) is accepted as a
            // fallback for older shapes and test fixtures.
            if dict["token"] != nil || dict["access_token"] != nil {
                return [credential(from: dict)].compactMap { $0 }
            }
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
        // The OAuth token is nested under `token`; a flat object is read as its
        // own token for the fallback shapes.
        let token = (dict["token"] as? [String: Any]) ?? dict
        guard let access = token["access_token"] as? String, !access.isEmpty else { return nil }
        // The address lives on the OUTER object, not inside `token`:
        // `id_token_email` is where agy caches it so the big id_token JWT can be
        // omitted from the keychain.
        let email = (dict["id_token_email"] as? String)
            ?? (dict["email"] as? String)
            ?? (dict["account"] as? String)
        let refresh = (token["refresh_token"] as? String) ?? (dict["refresh_token"] as? String)
        // Present only on enterprise/GCP logins; a consumer login has none, and
        // the project is resolved at fetch time via loadCodeAssist instead.
        let project = (dict["project_id"] as? String)
            ?? (dict["project"] as? String)
            ?? (dict["cloudaicompanion_project"] as? String)
        return GoogleCredential(
            email: email,
            accessToken: access,
            refreshToken: refresh,
            expiresAt: expiry(from: token),
            project: project
        )
    }

    /// The token's expiry. `agy` writes `expiry` as a Go `RFC3339Nano` string —
    /// a numeric UTC offset and up to nine fractional-second digits — which the
    /// robust parser below handles. Other shapes (`expiry_date` in epoch
    /// milliseconds, `expires_at` in seconds or RFC3339) are read too.
    ///
    /// `expires_in` is deliberately ignored: agy serialises it beside `expiry`
    /// as the lifetime at mint time, and adding it to `now` would make a token
    /// that expired days ago look fresh for another hour on every poll.
    static func expiry(from token: [String: Any]) -> Date? {
        if let text = token["expiry"] as? String, let date = date(text) { return date }
        if let ms = numeric(token["expiry_date"]) { return Date(timeIntervalSince1970: ms / 1000) }
        if let value = token["expires_at"] {
            if let secs = numeric(value) { return Date(timeIntervalSince1970: secs) }
            if let text = value as? String, let date = date(text) { return date }
        }
        return nil
    }

    /// RFC3339 / RFC3339Nano, tolerant of a fractional part longer than the
    /// three digits `ISO8601DateFormatter` accepts (Go emits up to nine): the
    /// fraction is truncated to three before parsing, and a value without a
    /// fraction is parsed too.
    static func date(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let truncated = trimmed.replacingOccurrences(
            of: #"(\.\d{3})\d+"#, with: "$1", options: .regularExpression
        )
        for options in [[.withInternetDateTime, .withFractionalSeconds],
                        [.withInternetDateTime]] as [ISO8601DateFormatter.Options] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: truncated) { return date }
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    private static func numeric(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String { return Double(s) }
        return nil
    }
}
