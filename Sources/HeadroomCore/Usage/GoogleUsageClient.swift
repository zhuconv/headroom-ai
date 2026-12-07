import Foundation

/// Fetches Antigravity / Gemini quota for one account.
///
/// The token, in order of preference:
///  1. The account's own — what the browser sign-in stored, which `Poller`
///     renews through `GoogleOAuth` before it lapses (an account imported from
///     `agy` earlier is renewed the same way).
///  2. The live `agy` login in the keychain, when it is this address and still
///     valid — read only when the account's own token is not usable.
/// Nothing usable is `unauthorized`, which — Google having an OAuth path now —
/// flags the row for a fresh browser sign-in, like Claude Code and Codex.
public struct GoogleUsageClient: UsageProvider {
    private let session: URLSession
    private let store: GoogleCredentialStore

    public init(session: URLSession = .shared, store: GoogleCredentialStore = .keychain()) {
        self.session = session
        self.store = store
    }

    public func fetch(account: Account) async throws -> AccountUsage {
        let (token, credential) = try usableToken(for: account)
        var project = credential?.project ?? account.accountId
        if project == nil {
            project = try await loadProject(token: token)
        }
        let data = try await retrieveQuota(token: token, project: project)
        return try GoogleUsage.parse(data, fetchedAt: Date())
    }

    /// The account's own token while it is valid, else the live `agy` login at
    /// this address. Neither is `unauthorized`.
    private func usableToken(for account: Account) throws -> (token: String, credential: GoogleCredential?) {
        if !account.accessToken.isEmpty && account.expiresAt > Date() {
            return (account.accessToken, nil)
        }
        let credential = (try? store.credentials())?.first {
            matches($0, account) && !$0.accessToken.isEmpty && !$0.isExpired()
        }
        guard let credential else { throw UsageError.unauthorized }
        return (credential.accessToken, credential)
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
        (try? await loadCodeAssist(token: token))?["cloudaicompanionProject"] as? String
    }

    private func loadCodeAssist(token: String) async throws -> [String: Any] {
        var request = URLRequest(url: HeadroomConstants.googleLoadCodeAssistURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(HeadroomConstants.googleUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "metadata": ["ideType": "ANTIGRAVITY", "platform": "DARWIN_ARM64", "pluginType": "GEMINI"],
        ])
        let (data, response) = try await session.data(for: request)
        try checkStatus(response, body: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return object
    }
}

extension GoogleUsageClient: PlanReporting {
    /// Read from the same `loadCodeAssist`: a Google One subscription is its
    /// paid tier, by name ("Google AI Ultra").
    public func planName(account: Account) async throws -> String? {
        let object = try await loadCodeAssist(token: try usableToken(for: account).token)
        return PlanName.google(
            paidTier: (object["paidTier"] as? [String: Any])?["name"] as? String,
            currentTier: (object["currentTier"] as? [String: Any])?["id"] as? String
        )
    }
}
