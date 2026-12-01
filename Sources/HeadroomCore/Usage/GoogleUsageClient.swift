import Foundation

/// Fetches Antigravity / Gemini quota for one account, using the token `agy`
/// currently holds.
///
/// Headroom does not refresh Google tokens (that would need Google's client
/// secret): it reads the keychain fresh each time and uses whatever `agy` last
/// stored. An expired token with `agy` not running to renew it surfaces as
/// `unauthorized`, which the row turns into "open Antigravity to refresh" —
/// never a dead bar pretending to be live.
public struct GoogleUsageClient: UsageProvider {
    private let session: URLSession
    private let store: GoogleCredentialStore

    public init(session: URLSession = .shared, store: GoogleCredentialStore = .keychain()) {
        self.session = session
        self.store = store
    }

    public func fetch(account: Account) async throws -> AccountUsage {
        // Freshest token wins: re-read what `agy` holds right now, falling back
        // to the copy the account was imported with.
        let credential = (try? store.credentials())?.first { matches($0, account) }
        let token = credential.map(\.accessToken) ?? account.accessToken
        guard !token.isEmpty else { throw UsageError.unauthorized }
        if credential?.isExpired() == true { throw UsageError.unauthorized }

        var project = credential?.project ?? account.accountId
        if project == nil {
            project = try await loadProject(token: token)
        }
        let data = try await retrieveQuota(token: token, project: project)
        return try GoogleUsage.parse(data, fetchedAt: Date())
    }

    /// A credential belongs to this account when the emails match; a blob that
    /// named no email (a single login) matches the account that carries none.
    private func matches(_ credential: GoogleCredential, _ account: Account) -> Bool {
        guard let credentialEmail = credential.email?.lowercased() else { return true }
        return credentialEmail == account.email.lowercased()
    }

    private func retrieveQuota(token: String, project: String?) async throws -> Data {
        var request = URLRequest(url: HeadroomConstants.googleQuotaURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(HeadroomConstants.googleUserAgent, forHTTPHeaderField: "User-Agent")
        // The project goes in the BODY only. It must NOT be sent as
        // `X-Goog-User-Project`: a consumer's `cloudaicompanionProject` is a
        // Google-managed tenant project, and putting it in that header makes the
        // API gateway answer 403 USER_PROJECT_DENIED. That header is for a
        // user-owned GCP billing project, which a consumer login does not have.
        request.httpBody = try JSONSerialization.data(withJSONObject: project.map { ["project": $0] } ?? [:])
        let (data, response) = try await session.data(for: request)
        try checkStatus(response, body: data)
        return data
    }

    /// Code Assist ties a free user's quota to a `cloudaicompanionProject`.
    /// When the stored credential did not carry one, this one read-only call —
    /// the same `loadCodeAssist` `agy` makes at startup — supplies it. Its
    /// failure is swallowed: the quota call is still attempted without a
    /// project, which is enough for accounts the server resolves by token alone.
    private func loadProject(token: String) async throws -> String? {
        var request = URLRequest(url: HeadroomConstants.googleLoadCodeAssistURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(HeadroomConstants.googleUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "metadata": ["ideType": "ANTIGRAVITY", "platform": "DARWIN_ARM64", "pluginType": "GEMINI"],
        ])
        guard let (data, response) = try? await session.data(for: request),
              (try? checkStatus(response, body: data)) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["cloudaicompanionProject"] as? String
    }
}
