import Testing
import Foundation
import os
@testable import HeadroomCore

// All client ids and secrets here are fake, shaped like the real ones.
private let preferredID = "1071006060591-" + String(repeating: "a", count: 32) + ".apps.googleusercontent.com"
private let otherID = "222222222222-" + String(repeating: "b", count: 32) + ".apps.googleusercontent.com"
private let secretA = "GOCSPX-" + String(repeating: "A", count: 28)
private let secretB = "GOCSPX-" + String(repeating: "B", count: 28)

// MARK: - Reading agy's client registrations from its binary

@Test func scanFindsClientsAndSecretsPreferringTheSignInClient() throws {
    // Go packs strings back to back with no separators — mimic that.
    let blob = Data(("zzz\(otherID)xx\u{0}\(secretB)tail\(preferredID)%q\(secretA)more\(secretA)").utf8)
    let clients = try #require(AgyOAuthClients.scan(blob))
    #expect(clients.clientIDs == [preferredID, otherID])        // sign-in client first
    #expect(clients.secrets == [secretA, secretB])              // deduplicated
}

@Test func scanRejectsTruncatedSecretsAndNeedsBothHalves() {
    #expect(AgyOAuthClients.scan(Data("\(preferredID) GOCSPX-short!".utf8)) == nil)   // no valid secret
    #expect(AgyOAuthClients.scan(Data("only \(secretA) here".utf8)) == nil)             // no client id
}

// MARK: - The sign-in URL

@Test func authorizationURLIsAgysLoopbackSignIn() throws {
    let oauth = GoogleOAuth(clients: { AgyOAuthClients(clientIDs: [preferredID, otherID], secrets: [secretA]) })
    let pkce = PKCE(verifier: "verifier", state: "state123")
    let url = oauth.authorizationURL(pkce: pkce, redirectURI: "http://localhost:5555/auth/callback")
    let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(url.host == "accounts.google.com")
    #expect(items["client_id"] == preferredID)
    #expect(items["redirect_uri"] == "http://localhost:5555/auth/callback")
    #expect(items["response_type"] == "code")
    #expect(items["code_challenge"] == pkce.challenge)
    #expect(items["code_challenge_method"] == "S256")
    #expect(items["state"] == "state123")
    #expect(items["access_type"] == "offline")                  // a refresh token
    #expect(items["prompt"]?.contains("consent") == true)       // ...even on a second sign-in
    #expect(items["prompt"]?.contains("select_account") == true) // "add an account": always pick
    let scopes = Set((items["scope"] ?? "").split(separator: " ").map(String.init))
    #expect(scopes.isSuperset(of: ["openid", "https://www.googleapis.com/auth/cloud-platform",
                                   "https://www.googleapis.com/auth/userinfo.email"]))
    #expect(oauth.requiredPort == 0)
}

@Test func formEncodingEscapesEverythingButUnreserved() {
    let body = String(decoding: GoogleOAuth.formEncoded(["b": "1//x+y=z w", "a": "GOCSPX-ok_~."]), as: UTF8.self)
    #expect(body == "a=GOCSPX-ok_~.&b=1%2F%2Fx%2By%3Dz%20w")
}

// MARK: - Token requests against a stubbed endpoint

final class GoogleTokenStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: (([String: String]) -> (Int, String))?
    nonisolated(unsafe) static var calls: [[String: String]] = []
    nonisolated(unsafe) static var contentTypes: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
        }
        var form: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if kv.count == 2 { form[kv[0]] = kv[1] }
        }
        Self.calls.append(form)
        Self.contentTypes.append(request.value(forHTTPHeaderField: "Content-Type") ?? "")
        let (status, json) = Self.respond?(form) ?? (500, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct GoogleTokenRequests {
    let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GoogleTokenStub.self]
        return URLSession(configuration: config)
    }()
    let clients = AgyOAuthClients(clientIDs: [preferredID, otherID], secrets: [secretA, secretB])

    func oauth(_ memory: OSAllocatedUnfairLock<[String: String]>) -> GoogleOAuth {
        let clients = self.clients
        return GoogleOAuth(session: session, clients: { clients }, memory: memory)
    }

    init() { GoogleTokenStub.calls = []; GoogleTokenStub.contentTypes = [] }

    @Test func exchangeTriesSecretsUntilOneIsAcceptedAndRemembersIt() async throws {
        let memory = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        GoogleTokenStub.respond = { form in
            form["client_secret"] == secretB
                ? (200, #"{"access_token":"AT","refresh_token":"RT","expires_in":3599,"id_token":"h.p.s"}"#)
                : (401, #"{"error":"invalid_client"}"#)
        }
        let tokens = try await oauth(memory).exchange(code: "4/code", pkce: PKCE(verifier: "v", state: "s"), redirectURI: "http://localhost:1/auth/callback")
        #expect(tokens.accessToken == "AT" && tokens.refreshToken == "RT" && tokens.idToken == "h.p.s")
        #expect(GoogleTokenStub.calls.map { $0["client_secret"] } == [secretA, secretB])
        #expect(GoogleTokenStub.calls.allSatisfy { $0["client_id"] == preferredID && $0["grant_type"] == "authorization_code" && $0["code_verifier"] == "v" && $0["code"] == "4/code" })
        #expect(GoogleTokenStub.contentTypes.allSatisfy { $0 == "application/x-www-form-urlencoded" })
        #expect(memory.withLock { $0 } == [preferredID: secretB])
    }

    @Test func refreshKeepsTheRefreshTokenGoogleDoesNotRotate() async throws {
        let memory = OSAllocatedUnfairLock<[String: String]>(initialState: [preferredID: secretB])
        GoogleTokenStub.respond = { form in
            form["client_id"] == preferredID && form["client_secret"] == secretB && form["grant_type"] == "refresh_token"
                ? (200, #"{"access_token":"AT2","expires_in":3599}"#)
                : (401, #"{"error":"invalid_client"}"#)
        }
        let tokens = try await oauth(memory).refresh(refreshToken: "1//keep")
        #expect(tokens.accessToken == "AT2" && tokens.refreshToken == "1//keep")
        #expect(GoogleTokenStub.calls.count == 1)                     // the remembered secret only
    }

    @Test func refreshFallsThroughToTheClientThatMintedAnImportedToken() async throws {
        // An agy-imported token belongs to the other client: the preferred one
        // authenticates (right secret) but refuses the grant.
        let memory = OSAllocatedUnfairLock<[String: String]>(initialState: [preferredID: secretB])
        GoogleTokenStub.respond = { form in
            switch (form["client_id"], form["client_secret"]) {
            case (preferredID, _): return (400, #"{"error":"unauthorized_client"}"#)
            case (otherID, secretA): return (200, #"{"access_token":"AT3","expires_in":3599}"#)
            default: return (401, #"{"error":"invalid_client"}"#)
            }
        }
        let tokens = try await oauth(memory).refresh(refreshToken: "1//agy")
        #expect(tokens.accessToken == "AT3")
        #expect(GoogleTokenStub.calls.map { $0["client_id"] } == [preferredID, otherID])
    }

    @Test func aGrantNoClientAcceptsIsDead() async throws {
        let memory = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        GoogleTokenStub.respond = { _ in (400, #"{"error":"invalid_grant"}"#) }
        await #expect(throws: OAuthError.invalidGrant) { try await oauth(memory).refresh(refreshToken: "revoked") }
    }

    @Test func secretsNoClientAcceptsAreAClientProblemNotADeadGrant() async throws {
        let memory = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        GoogleTokenStub.respond = { _ in (401, #"{"error":"invalid_client"}"#) }
        await #expect(throws: OAuthError.googleClientRejected) { try await oauth(memory).refresh(refreshToken: "x") }
    }

    @Test func aServerErrorStopsRatherThanHammering() async throws {
        let memory = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        GoogleTokenStub.respond = { _ in (503, "{}") }
        await #expect(throws: OAuthError.http(503)) { try await oauth(memory).refresh(refreshToken: "x") }
        #expect(GoogleTokenStub.calls.count == 1)
    }
}

// MARK: - Identity

@Test func googleIdentityComesFromTheIdTokenEmail() async throws {
    let payload = Data(#"{"email":"u@gmail.com","azp":"x"}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    let flow = LoginFlow(store: AccountStore(secrets: InMemorySecretStore()), openURL: { _ in })
    let identity = try await flow.accountIdentity(
        provider: .google,
        tokens: Tokens(accessToken: "a", refreshToken: "r", expiresAt: Date(), idToken: "h.\(payload).s"),
        profileFactory: { _ in throw OAuthError.cancelled }
    )
    #expect(identity.email == "u@gmail.com")
    #expect(identity.accountId == nil)
}
