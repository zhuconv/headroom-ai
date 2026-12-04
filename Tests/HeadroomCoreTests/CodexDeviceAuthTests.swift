import Testing
import Foundation
import os
@testable import HeadroomCore

private func mockDeviceSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockProtocol.self]
    return URLSession(configuration: configuration)
}

private let userCodePath = HeadroomConstants.openAIDeviceUserCodeURL.path
private let pollPath = HeadroomConstants.openAIDeviceTokenURL.path
private let tokenPath = HeadroomConstants.openAITokenURL.path

/// The shape OpenAI answered with on 2026-12-03, ids made up: `interval` is a
/// string.
private let issued = Data(#"""
{"device_auth_id":"deviceauth_1","user_code":"ABCD-EFGHI","interval":"5","expires_at":"2026-12-04T03:48:00.394321+00:00"}
"""#.utf8)
/// Polling before the code has been entered, as observed the same day.
private let pending = Data(#"""
{"error":{"message":"Device authorization is pending. Please try again.","type":"invalid_request_error","param":null,"code":"deviceauth_authorization_pending"}}
"""#.utf8)
/// And for an id OpenAI does not know, which Codex keeps polling through.
private let notFound = Data(#"""
{"error":{"message":"Resource not found","type":"invalid_request_error","param":null,"code":"deviceauth_not_found"}}
"""#.utf8)
private let granted = Data(#"""
{"authorization_code":"auth-code","code_challenge":"challenge","code_verifier":"server-verifier"}
"""#.utf8)

private func idToken(_ claims: String) -> String {
    "h.\(Data(claims.utf8).base64URLEncoded).s"
}

private func tokenReply(idToken: String) -> Data {
    Data(#"{"access_token":"access","refresh_token":"refresh","id_token":"\#(idToken)","expires_in":864000}"#.utf8)
}

private let completeIdentity = idToken(#"""
{"email":"device@account.pl","https://api.openai.com/auth":{"chatgpt_account_id":"acc-7","chatgpt_plan_type":"plus"}}
"""#)

/// The waits between polls, recorded instead of waited.
private final class Pauses: Sendable {
    private let lock = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
    var all: [TimeInterval] { lock.withLock { $0 } }
    func record(_ seconds: TimeInterval) { lock.withLock { $0.append(seconds) } }
}

/// Lets a test wait until the code has been handed to `show`.
private actor CodeShown {
    private var shown = false
    private var waiting: CheckedContinuation<Void, Never>?

    func fire() {
        shown = true
        waiting?.resume()
        waiting = nil
    }

    func wait() async {
        if shown { return }
        await withCheckedContinuation { waiting = $0 }
    }
}

private func sentJSON() throws -> [String: String] {
    let data = try #require(MockProtocol.lastBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
}

private func sentForm() throws -> [String: String] {
    let text = try #require(MockProtocol.lastBody.flatMap { String(data: $0, encoding: .utf8) })
    var fields: [String: String] = [:]
    for pair in text.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
        fields[parts[0]] = parts.count > 1 ? parts[1] : ""
    }
    return fields
}

extension NetworkTests {
    @Suite struct CodexDeviceAuthTests {
        @Test func aCodeRequestNamesCodexsClientAndReadsTheStringInterval() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [userCodePath: (200, issued)]

            let code = try await CodexDeviceAuth(session: mockDeviceSession()).requestCode()

            #expect(code.userCode == "ABCD-EFGHI")
            #expect(code.deviceAuthID == "deviceauth_1")
            #expect(code.interval == 5)
            #expect(code.verificationURL.absoluteString == "https://auth.openai.com/codex/device")
            #expect(MockProtocol.lastURL == HeadroomConstants.openAIDeviceUserCodeURL)
            #expect(MockProtocol.lastMethod == "POST")
            #expect(MockProtocol.lastHeaders["Content-Type"] == "application/json")
            #expect(try sentJSON() == ["client_id": HeadroomConstants.openAIClientID])
        }

        @Test func aNumericIntervalAndTheUsercodeSpellingAreReadToo() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [userCodePath: (200, Data(#"{"device_auth_id":"d","usercode":"WXYZ-12345","interval":7}"#.utf8))]

            let code = try await CodexDeviceAuth(session: mockDeviceSession()).requestCode()

            #expect(code.userCode == "WXYZ-12345")
            #expect(code.interval == 7)
        }

        @Test func withNoUsableIntervalPollingWaitsFiveSeconds() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            for interval in [#""#, #","interval":"soon""#] {
                MockProtocol.routes = [userCodePath: (200, Data(#"{"device_auth_id":"d","user_code":"C"\#(interval)}"#.utf8))]
                let code = try await CodexDeviceAuth(session: mockDeviceSession()).requestCode()
                #expect(code.interval == 5)
            }
        }

        /// Zero is not a wait: it would poll OpenAI in a tight loop.
        @Test func aZeroIntervalStillWaitsASecond() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [userCodePath: (200, Data(#"{"device_auth_id":"d","user_code":"C","interval":"0"}"#.utf8))]

            let code = try await CodexDeviceAuth(session: mockDeviceSession()).requestCode()

            #expect(code.interval == 1)
        }

        /// What Codex reports as device-code login not being enabled.
        @Test func a404ToTheCodeRequestMeansNoDeviceCodes() async {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [userCodePath: (404, Data())]

            await #expect(throws: OAuthError.deviceCodeUnavailable) {
                _ = try await CodexDeviceAuth(session: mockDeviceSession()).requestCode()
            }
        }

        @Test func aSignInWaitsForTheCodeThenRedeemsItWithOpenAIsVerifier() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [
                userCodePath: (200, issued),
                tokenPath: (200, tokenReply(idToken: completeIdentity)),
            ]
            MockProtocol.queued = [pollPath: [(403, pending), (404, notFound), (200, granted)]]
            let pauses = Pauses()
            let shown = OSAllocatedUnfairLock<[String]>(initialState: [])
            let store = AccountStore(secrets: InMemorySecretStore())
            let flow = LoginFlow(store: store) { _ in
                Issue.record("A device-code sign-in opened a browser")
            }

            let account = try await flow.logInWithDeviceCode(
                auth: CodexDeviceAuth(session: mockDeviceSession(), pause: { pauses.record($0) })
            ) { code in
                shown.withLock { $0.append(code.userCode) }
            }

            #expect(shown.withLock { $0 } == ["ABCD-EFGHI"])
            #expect(pauses.all == [5, 5])
            #expect(MockProtocol.requestedPaths == [userCodePath, pollPath, pollPath, pollPath, tokenPath])
            // Redeemed as Codex redeems it: a form, the device callback as the
            // redirect, and the verifier OpenAI handed back.
            #expect(MockProtocol.lastHeaders["Content-Type"] == "application/x-www-form-urlencoded")
            #expect(try sentForm() == [
                "grant_type": "authorization_code",
                "code": "auth-code",
                "redirect_uri": "https://auth.openai.com/deviceauth/callback",
                "client_id": HeadroomConstants.openAIClientID,
                "code_verifier": "server-verifier",
            ])
            #expect(account.provider == .openai)
            #expect(account.email == "device@account.pl")
            #expect(account.accountId == "acc-7")
            #expect(account.plan == "plus")
            #expect(account.accessToken == "access")
            #expect(account.refreshToken == "refresh")
            #expect(try store.load().map(\.id) == [account.id])
        }

        /// The way back for a Codex row whose refresh token died: the same
        /// entry, fresh tokens, and no longer waiting to be signed in again.
        @Test func aDeviceCodeSignInRenewsTheAccountAlreadyStored() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [
                userCodePath: (200, issued),
                pollPath: (200, granted),
                tokenPath: (200, tokenReply(idToken: completeIdentity)),
            ]
            let store = AccountStore(secrets: InMemorySecretStore())
            let dead = try store.upsert(Account(
                provider: .openai, email: "device@account.pl",
                accessToken: "old", refreshToken: "dead", accountId: "acc-7", needsReauth: true
            ))
            let flow = LoginFlow(store: store) { _ in }

            let renewed = try await flow.logInWithDeviceCode(
                auth: CodexDeviceAuth(session: mockDeviceSession(), pause: { _ in })
            ) { _ in }

            #expect(renewed.id == dead.id)
            let saved = try store.load()
            #expect(saved.count == 1)
            #expect(saved.first?.refreshToken == "refresh")
            #expect(saved.first?.needsReauth == false)
        }

        @Test func aCodeNobodyEntersExpiresAndEveryPollNamesTheSignIn() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [pollPath: (403, pending)]
            let pauses = Pauses()
            let auth = CodexDeviceAuth(session: mockDeviceSession(), pause: { pauses.record($0) })
            let code = CodexDeviceCode(deviceAuthID: "deviceauth_1", userCode: "ABCD-EFGHI", interval: 5)

            await #expect(throws: OAuthError.deviceCodeExpired) {
                _ = try await auth.authorization(for: code, lifetime: 0)
            }
            #expect(pauses.all.isEmpty)
            #expect(MockProtocol.lastURL == HeadroomConstants.openAIDeviceTokenURL)
            #expect(try sentJSON() == ["device_auth_id": "deviceauth_1", "user_code": "ABCD-EFGHI"])
        }

        @Test func anyOtherAnswerWhilePollingEndsTheSignIn() async {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.queued = [pollPath: [(403, pending), (400, Data())]]
            let auth = CodexDeviceAuth(session: mockDeviceSession(), pause: { _ in })
            let code = CodexDeviceCode(deviceAuthID: "d", userCode: "C", interval: 5)

            await #expect(throws: OAuthError.http(400)) {
                _ = try await auth.authorization(for: code, lifetime: 60)
            }
        }

        @Test func anIncompleteIdentityStoresNothing() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [
                userCodePath: (200, issued),
                pollPath: (200, granted),
                tokenPath: (200, tokenReply(idToken: idToken(#"{"email":"device@account.pl"}"#))),
            ]
            let store = AccountStore(secrets: InMemorySecretStore())
            let flow = LoginFlow(store: store) { _ in }

            await #expect(throws: OAuthError.incompleteCodexIdentity) {
                _ = try await flow.logInWithDeviceCode(
                    auth: CodexDeviceAuth(session: mockDeviceSession(), pause: { _ in })
                ) { _ in }
            }
            #expect(try store.load().isEmpty)
        }

        /// "Cancel" in the panel cancels the task; the five-second wait between
        /// polls has to end with it rather than run out first.
        @Test func cancellingTheSignInCutsTheWaitShort() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            MockProtocol.routes = [userCodePath: (200, issued), pollPath: (403, pending)]
            let shown = CodeShown()
            let flow = LoginFlow(store: AccountStore(secrets: InMemorySecretStore())) { _ in }
            let task = Task {
                try await flow.logInWithDeviceCode(auth: CodexDeviceAuth(session: mockDeviceSession())) { _ in
                    await shown.fire()
                }
            }

            await shown.wait()
            task.cancel()
            let cancelled = Date()
            await #expect(throws: (any Error).self) {
                _ = try await task.value
            }
            #expect(Date().timeIntervalSince(cancelled) < 2)
        }
    }
}
