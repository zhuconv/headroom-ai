import Foundation
import os

/// The OAuth client registrations the Antigravity CLI (`agy`) ships, read from
/// its installed binary at run time.
///
/// `agy` is an installed application, and an installed app's Google OAuth
/// client carries a secret that Google itself does not treat as confidential —
/// it sits in every copy of the binary. Headroom reads it from there, the way
/// `agyswap` does, instead of copying Google's credential into this source tree.
///
/// Signing in with `agy`'s OWN client is the point: the Antigravity quota pool
/// (Gemini 4 Neon / Carbon / Hydrogen) belongs to that product identity, and a
/// token minted by any other client — gemini-cli's, say — is a different one.
public struct AgyOAuthClients: Sendable, Equatable {
    /// Every client id in the binary, the Antigravity sign-in client first.
    public let clientIDs: [String]
    /// Every installed-app secret in the binary. They are not labelled with
    /// the client they belong to, so a token request tries them in turn.
    public let secrets: [String]

    /// The Google Cloud project of the client Antigravity signs in with — the
    /// registration the community Antigravity tools use. Preferred because the
    /// binary carries several (other clients serve other features). Public: it
    /// is the leading part of a client id, which every sign-in URL shows.
    static let signInProject = "1071006060591"

    public init(clientIDs: [String], secrets: [String]) {
        self.clientIDs = clientIDs
        self.secrets = secrets
    }

    /// Finds the client ids (`<project>-<id>.apps.googleusercontent.com`) and
    /// installed-app secrets (`GOCSPX-` and 28 characters) in a binary's bytes.
    /// Nil when either is missing — there is nothing to sign in with.
    public static func scan(_ data: Data) -> AgyOAuthClients? {
        let ids = Set(occurrences(of: ".apps.googleusercontent.com", in: data).compactMap { clientID(before: $0, in: data) })
        let secrets = Set(occurrences(of: "GOCSPX-", in: data).compactMap { secret(at: $0, in: data) })
        let sorted = ids.sorted()
        let preferred = sorted.filter { $0.hasPrefix(signInProject + "-") } + sorted.filter { !$0.hasPrefix(signInProject + "-") }
        guard !preferred.isEmpty, !secrets.isEmpty else { return nil }
        return AgyOAuthClients(clientIDs: preferred, secrets: secrets.sorted())
    }

    private static let cache = OSAllocatedUnfairLock<AgyOAuthClients?>(initialState: nil)

    /// The installed `agy`'s clients. Kept once found; NOT kept when missing, so
    /// installing `agy` later works without restarting Headroom. The binary is
    /// mapped rather than loaded — it is a couple of hundred megabytes. A GUI
    /// app has no shell `PATH`, so the usual install locations are checked.
    public static func installed(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> AgyOAuthClients? {
        if let cached = cache.withLock({ $0 }) { return cached }
        let candidates = [
            home.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        for path in candidates {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped), let found = scan(data) else { continue }
            cache.withLock { $0 = found }
            return found
        }
        return nil
    }

    private static func occurrences(of needle: String, in data: Data) -> [Range<Data.Index>] {
        let pattern = Data(needle.utf8)
        var found: [Range<Data.Index>] = []
        var start = data.startIndex
        while start < data.endIndex, let range = data.range(of: pattern, in: start..<data.endIndex) {
            found.append(range)
            start = range.upperBound
        }
        return found
    }

    /// `<digits>-<lowercase id>` immediately before the `.apps…` suffix.
    private static func clientID(before suffix: Range<Data.Index>, in data: Data) -> String? {
        var idStart = suffix.lowerBound
        while idStart > data.startIndex, isIDByte(data[idStart - 1]) { idStart -= 1 }
        guard idStart < suffix.lowerBound, idStart > data.startIndex, data[idStart - 1] == UInt8(ascii: "-") else { return nil }
        let dash = idStart - 1
        var projectStart = dash
        while projectStart > data.startIndex, isDigit(data[projectStart - 1]) { projectStart -= 1 }
        guard dash - projectStart >= 6 else { return nil }
        return String(decoding: data[projectStart..<suffix.upperBound], as: UTF8.self)
    }

    private static func secret(at prefix: Range<Data.Index>, in data: Data) -> String? {
        let end = prefix.upperBound + 28
        guard end <= data.endIndex, data[prefix.upperBound..<end].allSatisfy(isSecretByte) else { return nil }
        return String(decoding: data[prefix.lowerBound..<end], as: UTF8.self)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isIDByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x61...0x7a).contains(byte) || byte == UInt8(ascii: "_")
    }
    private static func isSecretByte(_ byte: UInt8) -> Bool {
        isIDByte(byte) || (0x41...0x5a).contains(byte) || byte == UInt8(ascii: "-")
    }
}

/// Google sign-in for Antigravity, through the browser like Claude Code and
/// Codex: `agy`'s own OAuth client, `agy`'s own loopback redirect, `agy`'s own
/// scopes — so the account's token is the same identity `agy`'s is, and the
/// quota it reads is the pool `agy` shows. Headroom then renews it itself.
public struct GoogleOAuth: OAuthProvider {
    private let session: URLSession
    private let clients: @Sendable () -> AgyOAuthClients?
    /// Which secret belongs to which client, learnt from accepted requests, so
    /// a renewal does not walk every secret each time. Shared across instances.
    private let memory: OSAllocatedUnfairLock<[String: String]>

    public static let sharedMemory = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    public init(
        session: URLSession = .shared,
        clients: @escaping @Sendable () -> AgyOAuthClients? = { AgyOAuthClients.installed() },
        memory: OSAllocatedUnfairLock<[String: String]> = GoogleOAuth.sharedMemory
    ) {
        self.session = session
        self.clients = clients
        self.memory = memory
    }

    /// Any free port: Google accepts a loopback redirect on any port for an
    /// installed app's client — which is how `agy` itself signs in.
    public var requiredPort: UInt16 { 0 }

    public func authorizationURL(pkce: PKCE, redirectURI: String) -> URL {
        var components = URLComponents(url: HeadroomConstants.googleAuthorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "client_id", value: clients()?.clientIDs.first ?? ""),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: HeadroomConstants.googleScopes),
            .init(name: "code_challenge", value: pkce.challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: pkce.state),
            // A refresh token, which is what keeps the row alive afterwards.
            .init(name: "access_type", value: "offline"),
            // The account picker every time — this is "add an account", so the
            // browser's current Google login must not be taken silently — and
            // the consent screen, without which Google issues no refresh token
            // to an account that has signed in before.
            .init(name: "prompt", value: "select_account consent"),
        ]
        return components.url!
    }

    public func exchange(code: String, pkce: PKCE, redirectURI: String) async throws -> Tokens {
        guard let clients = clients(), let clientID = clients.clientIDs.first else {
            throw OAuthError.googleClientUnavailable
        }
        // The code was issued to the client the sign-in URL named; only it can
        // redeem it. Its secret is whichever of the binary's it takes.
        return try await firstAccepted(
            attempts: candidates(for: [clientID], in: clients),
            fields: [
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": redirectURI,
                "code_verifier": pkce.verifier,
            ],
            previousRefresh: nil
        )
    }

    public func refresh(refreshToken: String) async throws -> Tokens {
        guard let clients = clients() else { throw OAuthError.googleClientUnavailable }
        // A refresh token belongs to the client that minted it. This app's own
        // sign-in uses the preferred client, but an account imported from `agy`
        // may belong to any of its registrations — so every client is tried,
        // the way agyswap renews `agy`'s tokens. Google does not rotate its
        // refresh tokens, so the one passed in stays the one stored.
        return try await firstAccepted(
            attempts: candidates(for: clients.clientIDs, in: clients),
            fields: ["grant_type": "refresh_token", "refresh_token": refreshToken],
            previousRefresh: refreshToken
        )
    }

    /// The pairs to try, in order: per client, its known secret when one has
    /// been learnt, otherwise every secret.
    private func candidates(for clientIDs: [String], in clients: AgyOAuthClients) -> [(clientID: String, secret: String)] {
        let known = memory.withLock { $0 }
        return clientIDs.flatMap { id in (known[id].map { [$0] } ?? clients.secrets).map { (clientID: id, secret: $0) } }
    }

    /// Tries each client/secret pair until Google accepts one.
    ///
    /// Google authenticates the client before it looks at the grant, so the
    /// error says which half was wrong: `invalid_client` — this secret is not
    /// this client's, try the next; `unauthorized_client` or `invalid_grant` —
    /// the client is fine but the token or code is not its, so its remaining
    /// secrets are skipped. `invalid_grant` means the grant is truly dead only
    /// when no client accepts it — then the account must sign in again.
    private func firstAccepted(
        attempts: [(clientID: String, secret: String)],
        fields: [String: String],
        previousRefresh: String?
    ) async throws -> Tokens {
        var settled = Set<String>()
        var deadGrant = false
        for attempt in attempts where !settled.contains(attempt.clientID) {
            var form = fields
            form["client_id"] = attempt.clientID
            form["client_secret"] = attempt.secret
            let (status, response) = try await post(form)
            if (200..<300).contains(status) {
                guard let access = response?.accessToken else { throw OAuthError.responseWithoutToken }
                guard let refresh = response?.refreshToken ?? previousRefresh else { throw OAuthError.responseWithoutToken }
                memory.withLock { $0[attempt.clientID] = attempt.secret }
                return Tokens(
                    accessToken: access,
                    refreshToken: refresh,
                    expiresAt: Date().addingTimeInterval(response?.expiresIn ?? 3600),
                    idToken: response?.idToken
                )
            }
            switch response?.error {
            case "invalid_client", "invalid_request":
                continue
            case "unauthorized_client":
                settled.insert(attempt.clientID)
            case "invalid_grant":
                settled.insert(attempt.clientID)
                deadGrant = true
            default:
                throw OAuthError.http(status)
            }
        }
        if deadGrant { throw OAuthError.invalidGrant }
        throw OAuthError.googleClientRejected
    }

    private struct Response: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let idToken: String?
        let expiresIn: Double?
        let error: String?
    }

    private func post(_ form: [String: String]) async throws -> (Int, Response?) {
        var request = URLRequest(url: HeadroomConstants.googleTokenURL)
        request.httpMethod = "POST"
        // Google's token endpoint takes a form, not the JSON the other two
        // providers' endpoints accept.
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncoded(form)
        let (data, response) = try await session.data(for: request)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, try? decoder.decode(Response.self, from: data))
    }

    /// `application/x-www-form-urlencoded`, strictly: everything but the RFC
    /// 3986 unreserved characters is escaped. URLComponents would leave `+` and
    /// `/` alone, and a `+` in a form value reads as a space.
    public static func formEncoded(_ fields: [String: String]) -> Data {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        return Data(fields.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&").utf8)
    }

    /// The address a token belongs to, for when its `id_token` carried none.
    static func userinfoEmail(accessToken: String, session: URLSession = .shared) async -> String? {
        var request = URLRequest(url: HeadroomConstants.googleUserinfoURL)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["email"] as? String
    }
}
