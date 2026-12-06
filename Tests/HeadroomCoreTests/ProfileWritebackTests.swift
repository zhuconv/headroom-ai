import Foundation
import Testing
@testable import HeadroomCore

private struct SubscriptionUsage: UsageProvider {
    let duringRead: @Sendable () throws -> Void
    func fetch(account: Account) async throws -> AccountUsage {
        try duringRead()
        return AccountUsage(session: nil, weekly: nil, scoped: [], fetchedAt: Date(), staleness: .fresh)
    }
}

private struct SubscriptionRefusal: UsageProvider {
    let rateLimited: Bool
    func fetch(account: Account) async throws -> AccountUsage {
        throw rateLimited ? UsageError.rateLimited : UsageError.organizationNotAllowed
    }
}

private func subscriptionAccount() -> Account {
    Account(provider: .anthropic, email: "synthetic@example.invalid", accessToken: "old-access",
            refreshToken: "old-refresh", expiresAt: .distantFuture, hasSubscription: true,
            organizationUUID: "workspace-a")
}

private func endedProfile() -> AnthropicProfile {
    AnthropicProfile(email: "synthetic@example.invalid", plan: nil, hasSubscription: false,
                     organizationUUID: "workspace-a", subscriptionStatus: "canceled")
}

@Test(arguments: [false, true]) func subscriptionProfileCannotOverwriteANewerSignIn(rateLimited: Bool) async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    let original = subscriptionAccount()
    try store.upsert(original)
    var replacement = original
    replacement.accessToken = "new-access"
    replacement.refreshToken = "new-refresh"
    let signedIn = replacement
    let poller = Poller(store: store, providers: [.anthropic: SubscriptionRefusal(rateLimited: rateLimited)],
                        profile: { _ in
                            try store.upsert(signedIn)
                            return endedProfile()
                        })
    _ = await poller.refresh(account: original)
    try check(try store.load() == [signedIn])
}

@Test func subscriptionRecoveryCannotOverwriteRotatedTokens() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    var original = subscriptionAccount()
    original.hasSubscription = false
    original.subscriptionStatus = "canceled"
    try store.upsert(original)
    var replacement = original
    replacement.accessToken = "rotated-access"
    replacement.refreshToken = "rotated-refresh"
    let rotated = replacement
    let usage = SubscriptionUsage(duringRead: { try store.update(rotated) })
    let poller = Poller(store: store, providers: [.anthropic: usage])
    _ = await poller.refresh(account: original)
    let saved = try store.load()[0]
    try check(saved.accessToken == rotated.accessToken && saved.refreshToken == rotated.refreshToken)
    try check(saved.id == rotated.id && !saved.subscriptionLapsed)
}

@Test func subscriptionProfileCannotResurrectARemovedWorkspace() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    let original = subscriptionAccount()
    let sibling = Account(provider: .anthropic, email: original.email, accessToken: "sibling-access",
                          refreshToken: "sibling-refresh", expiresAt: .distantFuture,
                          organizationUUID: "workspace-b")
    try store.upsert(original)
    try store.upsert(sibling)
    let poller = Poller(store: store, providers: [.anthropic: SubscriptionRefusal(rateLimited: false)],
                        profile: { _ in
                            try store.remove(id: original.id)
                            return endedProfile()
                        })
    _ = await poller.refresh(account: original)
    try check(try store.load() == [sibling])
}

@Test(arguments: [false, true]) func refusalCannotClaimASiblingsWorkspace(rateLimited: Bool) async throws {
    let data = try JSONSerialization.data(withJSONObject: [[
        "provider": "anthropic", "email": "synthetic@example.invalid", "organizationName": "Old Name",
        "accessToken": "old-access", "refreshToken": "old-refresh", "expiresAt": 4_000_000_000,
        "needsReauth": false, "hasSubscription": true
    ]])
    let store = AccountStore(secrets: InMemorySecretStore(data: data))
    let older = try store.load()[0]
    let sibling = Account(provider: .anthropic, email: older.email, accessToken: "new-access",
                          refreshToken: "new-refresh", expiresAt: .distantFuture,
                          organizationName: "New Name", hasSubscription: true, organizationUUID: "workspace-a")
    try store.upsert(sibling)
    let poller = Poller(store: store, providers: [.anthropic: SubscriptionRefusal(rateLimited: rateLimited)],
                        profile: { _ in endedProfile() })
    _ = await poller.refresh(account: older)
    var saved = try store.load()
    try check(saved.count == 2 && saved[0].id == older.id && saved[0].organizationUUID == nil)
    var relogin = sibling
    relogin.accessToken = "relogin-access"
    let signedIn = try store.upsert(relogin)
    saved = try store.load()
    try check(signedIn.id == sibling.id && saved[0].accessToken == "old-access")
    try check(saved[1].accessToken == "relogin-access")
}

@Test(arguments: [false, true]) func subscriptionProfileStillRecordsAnUncontendedChange(rateLimited: Bool) async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    let original = subscriptionAccount()
    try store.upsert(original)
    let poller = Poller(store: store, providers: [.anthropic: SubscriptionRefusal(rateLimited: rateLimited)],
                        profile: { _ in endedProfile() })
    _ = await poller.refresh(account: original)
    let saved = try store.load()[0]
    try check(saved.subscriptionLapsed && saved.id == original.id)
    try check(saved.accessToken == original.accessToken && saved.refreshToken == original.refreshToken)
}

private enum ProfileFailure: Error { case changedStoredAccount }
private func check(_ condition: @autoclosure () throws -> Bool) throws { if try !condition() { throw ProfileFailure.changedStoredAccount } }
