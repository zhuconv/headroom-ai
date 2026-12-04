import Foundation

/// The one-time code a Codex device-code sign-in shows. The person enters it at
/// `verificationURL` in any browser, on any device, while Headroom waits.
public struct CodexDeviceCode: Sendable, Equatable {
    /// Names this sign-in to the polling address. Never shown.
    let deviceAuthID: String
    /// What the person types, like `I4J0-YWLSK`.
    public let userCode: String
    /// Seconds between polls, as OpenAI asks.
    let interval: TimeInterval

    public var verificationURL: URL { HeadroomConstants.openAIDeviceVerificationURL }
}

extension CodexDeviceCode: CustomStringConvertible, CustomDebugStringConvertible {
    /// The id is what polling is answered for, so it stays out of descriptions.
    /// The code itself is on screen anyway.
    public var description: String { "CodexDeviceCode(deviceAuthID: <redacted>, userCode: \(userCode), interval: \(interval))" }
    public var debugDescription: String { description }
}

/// Codex's device-code sign-in, the flow behind `codex login --device-auth`
/// (Codex 0.172.0, `login/src/device_code_auth.rs`).
///
/// It needs no redirect and no port: OpenAI issues a one-time code, the person
/// enters it on OpenAI's page, and polling then hands over an authorisation
/// code together with its PKCE verifier. Redeemed at the token address, that
/// gives the same tokens and `id_token` as the browser sign-in, so the account
/// is identified, stored and renewed exactly like one added through the browser.
public struct CodexDeviceAuth: Sendable {
    private let session: URLSession
    private let pause: @Sendable (TimeInterval) async throws -> Void

    /// How long a code is good for — fifteen minutes, both in what OpenAI's
    /// reply says and in how long Codex itself waits.
    static let lifetime: TimeInterval = 15 * 60

    /// `pause` waits between polls. It has to throw on cancellation, as
    /// `Task.sleep` does, so that cancelling the sign-in stops it.
    public init(
        session: URLSession = .shared,
        pause: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.session = session
        self.pause = pause
    }

    /// Asks OpenAI for a one-time code.
    public func requestCode() async throws -> CodexDeviceCode {
        let (status, data) = try await post(
            HeadroomConstants.openAIDeviceUserCodeURL,
            ["client_id": HeadroomConstants.openAIClientID]
        )
        // What Codex reads as "device code login is not enabled for this
        // Codex server".
        if status == 404 { throw OAuthError.deviceCodeUnavailable }
        guard (200..<300).contains(status) else { throw OAuthError.http(status) }
        guard let reply = try? JSONDecoder().decode(UserCode.self, from: data) else {
            throw OAuthError.responseWithoutToken
        }
        return CodexDeviceCode(
            deviceAuthID: reply.deviceAuthID,
            userCode: reply.userCode,
            interval: max(1, reply.interval ?? 5)
        )
    }

    /// Waits until the code has been entered, then trades what that yields for
    /// tokens. Throws `deviceCodeExpired` once the code's fifteen minutes are up.
    public func tokens(for code: CodexDeviceCode) async throws -> Tokens {
        let grant = try await authorization(for: code, lifetime: Self.lifetime)
        // Form-encoded, as Codex redeems this code, with the device callback as
        // the redirect address and the verifier OpenAI handed back — this
        // sign-in never generated a PKCE pair of its own.
        return try await TokenExchange.perform(
            url: HeadroomConstants.openAITokenURL,
            fields: [
                "grant_type": "authorization_code",
                "code": grant.authorizationCode,
                "redirect_uri": HeadroomConstants.openAIDeviceRedirectURI,
                "client_id": HeadroomConstants.openAIClientID,
                "code_verifier": grant.codeVerifier,
            ],
            previousRefresh: nil,
            session: session,
            encoding: .form
        )
    }

    /// Polls at the interval OpenAI asked for until the code is entered.
    func authorization(for code: CodexDeviceCode, lifetime: TimeInterval) async throws -> Grant {
        let deadline = Date().addingTimeInterval(lifetime)
        while true {
            if let grant = try await poll(code) { return grant }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw OAuthError.deviceCodeExpired }
            try await pause(min(code.interval, left))
        }
    }

    /// One look: the grant once the code has been entered, nil while it has not.
    private func poll(_ code: CodexDeviceCode) async throws -> Grant? {
        let (status, data) = try await post(
            HeadroomConstants.openAIDeviceTokenURL,
            ["device_auth_id": code.deviceAuthID, "user_code": code.userCode]
        )
        switch status {
        case 200..<300:
            guard let grant = try? JSONDecoder().decode(Grant.self, from: data) else {
                throw OAuthError.responseWithoutToken
            }
            return grant
        // 403 `deviceauth_authorization_pending` until the code is entered.
        // Codex keeps waiting through a 404 as well, so this does too.
        case 403, 404:
            return nil
        default:
            throw OAuthError.http(status)
        }
    }

    private func post(_ url: URL, _ fields: [String: String]) async throws -> (Int, Data) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    /// The reply to `requestCode`. `interval` came as a string (`"5"`) on
    /// 2026-12-03; a number is read too. Codex accepts `usercode` as well as
    /// `user_code`, so this does too.
    private struct UserCode: Decodable {
        let deviceAuthID: String
        let userCode: String
        let interval: TimeInterval?

        private enum Keys: String, CodingKey {
            case deviceAuthID = "device_auth_id"
            case userCode = "user_code"
            case usercode
            case interval
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            deviceAuthID = try container.decode(String.self, forKey: .deviceAuthID)
            userCode = try container.decodeIfPresent(String.self, forKey: .userCode)
                ?? container.decode(String.self, forKey: .usercode)
            if let text = try? container.decode(String.self, forKey: .interval) {
                interval = TimeInterval(text.trimmingCharacters(in: .whitespaces))
            } else {
                interval = try? container.decode(TimeInterval.self, forKey: .interval)
            }
        }
    }

    /// What polling yields once the code has been entered. The reply also
    /// carries the matching `code_challenge`, which redeeming does not need.
    struct Grant: Decodable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        let authorizationCode: String
        let codeVerifier: String

        private enum CodingKeys: String, CodingKey {
            case authorizationCode = "authorization_code"
            case codeVerifier = "code_verifier"
        }

        /// Both halves redeem for tokens, so neither reaches a description.
        var description: String { "Grant(authorizationCode: <redacted>, codeVerifier: <redacted>)" }
        var debugDescription: String { description }
    }
}
