import Testing
import Foundation
@testable import HeadroomCore

private actor LegacyCalls {
    var renewals = 0
    var reads = 0
    func renewed() { renewals += 1 }
    func read() { reads += 1 }
}
private struct LegacyOAuth: OAuthProvider {
    let calls: LegacyCalls
    var requiredPort: UInt16 { 0 }
    func authorizationURL(pkce: PKCE, redirectURI: String) -> URL { URL(string: "https://example.invalid")! }
    func exchange(code: String, pkce: PKCE, redirectURI: String) async throws -> Tokens { throw OAuthError.cancelled }
    func refresh(refreshToken: String) async throws -> Tokens {
        await calls.renewed()
        if refreshToken.isEmpty { throw OAuthError.invalidGrant }
        return Tokens(accessToken: "renewed", refreshToken: refreshToken, expiresAt: .distantFuture)
    }
}
private struct LegacyUsage: UsageProvider {
    let calls: LegacyCalls
    var staleness: Staleness = .fresh
    var reject = false
    var duringRead: (@Sendable () throws -> Void)? = nil
    func fetch(account: Account) async throws -> AccountUsage {
        await calls.read()
        try duringRead?()
        if reject { throw UsageError.unauthorized }
        return AccountUsage(session: LimitWindow(percent: 35, resetsAt: nil, label: "5 hours"), weekly: nil,
                            scoped: [], fetchedAt: Date(), staleness: staleness)
    }
}

@Test func legacyGoogleReadsWithoutAttemptingEmptyRefresh() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    let account = Account(provider: .google, email: "legacy@example.invalid")
    try store.upsert(account)
    let calls = LegacyCalls()
    let poller = Poller(store: store, providers: [.google: LegacyUsage(calls: calls)], oauth: [.google: LegacyOAuth(calls: calls)])
    let result = await poller.refresh(account: account)
    #expect(result.session?.percent == 35)
    #expect(await calls.renewals == 0)
    #expect(await calls.reads == 1)
    #expect(try store.load()[0].needsReauth == false)
}

@Test func legacyGoogleFreshReadingClearsPreviousFalseReauth() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    var account = Account(provider: .google, email: "legacy@example.invalid")
    account.needsReauth = true
    try store.upsert(account)
    let calls = LegacyCalls()
    let poller = Poller(store: store, providers: [.google: LegacyUsage(calls: calls)], oauth: [.google: LegacyOAuth(calls: calls)])
    let result = await poller.refreshAll()
    #expect(result[account.id]?.session?.percent == 35)
    #expect(try store.load()[0].needsReauth == false)
}

@Test func legacyGoogleCachedReadingDoesNotConfirmRecovery() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    var account = Account(provider: .google, email: "legacy@example.invalid")
    account.needsReauth = true
    try store.upsert(account)
    let calls = LegacyCalls()
    let usage = LegacyUsage(calls: calls, staleness: .cached(since: .distantPast))
    let poller = Poller(store: store, providers: [.google: usage], oauth: [.google: LegacyOAuth(calls: calls)])
    _ = await poller.refresh(account: account)
    #expect(try store.load()[0].needsReauth)
    #expect(await calls.reads == 1)
}

@Test func legacyGoogleMissingCredentialsStillRequestsLogin() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    let account = Account(provider: .google, email: "legacy@example.invalid")
    try store.upsert(account)
    let calls = LegacyCalls()
    let poller = Poller(store: store, providers: [.google: LegacyUsage(calls: calls, reject: true)], oauth: [.google: LegacyOAuth(calls: calls)])
    _ = await poller.refresh(account: account)
    #expect(try store.load()[0].needsReauth)
    #expect(await calls.reads == 1)
    #expect(await calls.renewals == 0)
}

@Test func googleBrowserTokenStillRenews() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    let account = Account(provider: .google, email: "browser@example.invalid", accessToken: "expired", refreshToken: "synthetic-refresh")
    try store.upsert(account)
    let calls = LegacyCalls()
    let poller = Poller(store: store, providers: [.google: LegacyUsage(calls: calls)], oauth: [.google: LegacyOAuth(calls: calls)])
    _ = await poller.refresh(account: account)
    #expect(await calls.renewals == 1)
    #expect(await calls.reads == 1)
    #expect(try store.load()[0].accessToken == "renewed")
}

@Test func otherProvidersKeepTheirEmptyRefreshFailure() async throws {
    for provider in [Provider.anthropic, .openai] {
        let store = AccountStore(secrets: InMemorySecretStore())
        let account = Account(provider: provider, email: "other@example.invalid")
        try store.upsert(account)
        let calls = LegacyCalls()
        let poller = Poller(store: store, providers: [provider: LegacyUsage(calls: calls)], oauth: [provider: LegacyOAuth(calls: calls)])
        _ = await poller.refresh(account: account)
        #expect(await calls.renewals == 1)
        #expect(await calls.reads == 0)
        #expect(try store.load()[0].needsReauth)
    }
}

@Test func legacyGoogleReadCannotResurrectRemovedAccount() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    var account = Account(provider: .google, email: "legacy@example.invalid")
    account.needsReauth = true
    try store.upsert(account)
    let calls = LegacyCalls()
    let id = account.id
    let usage = LegacyUsage(calls: calls, duringRead: { try store.remove(id: id) })
    let poller = Poller(store: store, providers: [.google: usage], oauth: [.google: LegacyOAuth(calls: calls)])
    _ = await poller.refresh(account: account)
    #expect(try store.load().isEmpty)
    #expect(await calls.reads == 1)
}

@Test func legacyGoogleReadCannotOverwriteNewBrowserLogin() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    var account = Account(provider: .google, email: "legacy@example.invalid")
    account.needsReauth = true
    try store.upsert(account)
    var signedIn = Account(provider: .google, email: account.email, accessToken: "new-browser-token", refreshToken: "new-refresh", expiresAt: .distantFuture)
    signedIn.needsReauth = true
    let replacement = signedIn
    let calls = LegacyCalls()
    let usage = LegacyUsage(calls: calls, duringRead: { try store.upsert(replacement) })
    let poller = Poller(store: store, providers: [.google: usage], oauth: [.google: LegacyOAuth(calls: calls)])
    _ = await poller.refresh(account: account)
    #expect(try store.load()[0] == replacement)
    #expect(await calls.reads == 1)
}
