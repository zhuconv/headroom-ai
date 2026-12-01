import Testing
import Foundation
@testable import HeadroomCore

private func googleFixture() throws -> Data {
    let url = Bundle.module.url(forResource: "Fixtures/google_quota", withExtension: "json")
    return try Data(contentsOf: #require(url))
}

@Test func parsesEachEnabledBucketAsAUsedWindow() throws {
    let usage = try GoogleUsage.parse(googleFixture(), fetchedAt: Date())
    // Fraction remaining becomes percent used: 0.25 left -> 75% used; a full
    // 1.0 left -> 0% used. The disabled bucket and the one with no fraction
    // are left out, and the group's duplicate of "Gemini 4 Pro" is collapsed.
    #expect(usage.scoped.map(\.label) == ["Gemini 4 Pro", "Gemini 4 Flash"])
    #expect(usage.scoped.map { Int($0.percent) } == [75, 0])
    #expect(usage.session == nil)
    #expect(usage.weekly == nil)
    #expect(usage.windows.count == 2)
}

@Test func readsTheResetTimeIncludingFractionalSeconds() throws {
    let usage = try GoogleUsage.parse(googleFixture(), fetchedAt: Date())
    #expect(usage.scoped.first?.resetsAt == AnthropicUsage.date("2026-12-01T23:00:00Z"))
    #expect(usage.scoped.last?.resetsAt == AnthropicUsage.date("2026-12-02T08:00:00.500000Z"))
}

@Test func worstPercentDrivesTheMenuBarForGoogle() throws {
    let usage = try GoogleUsage.parse(googleFixture(), fetchedAt: Date())
    #expect(usage.worstPercent == 75)
    #expect(usage.knownPercent == 75)
}

@Test func aFractionAboveOneIsClampedToZeroUsed() throws {
    let data = Data(#"{"buckets":[{"displayName":"X","remainingFraction":1.01}]}"#.utf8)
    let usage = try GoogleUsage.parse(data, fetchedAt: Date())
    #expect(usage.scoped.first?.percent == 0)
}

@Test func anEmptyQuotaResponseIsNoWindowsRatherThanZeroes() throws {
    let usage = try GoogleUsage.parse(Data("{}".utf8), fetchedAt: Date())
    #expect(usage.windows.isEmpty)
    #expect(usage.knownPercent == nil)
}

@Test func trimsAccountLimitLabelsAndKeepsModelNames() throws {
    // The two account-level buckets Google actually returns, plus a per-model
    // one. "… Limit Remaining" is dropped (it clashes with the percent-used
    // number and overflows the column); a model name is untouched.
    let data = Data(#"""
    {"buckets":[{"displayName":"Weekly Limit Remaining","remainingFraction":0.0},
                {"displayName":"Five Hour Limit Remaining","remainingFraction":1.0},
                {"displayName":"Gemini 4 Pro","remainingFraction":0.5}]}
    """#.utf8)
    let usage = try GoogleUsage.parse(data, fetchedAt: Date())
    #expect(usage.scoped.map(\.label) == ["Weekly", "Five Hour", "Gemini 4 Pro"])
    // And the direction: 0.0 remaining is fully used, 1.0 remaining is unused.
    #expect(usage.scoped.map { Int($0.percent) } == [100, 0, 50])
}

// MARK: - Credential blob (the real agy shape)

/// go-keyring stores the secret as `go-keyring-base64:` + Base64(JSON).
private func keyringBlob(_ json: String) -> Data {
    Data(("go-keyring-base64:" + Data(json.utf8).base64EncodedString()).utf8)
}

/// agy's actual `StoredToken`: the OAuth fields nested under `token`, the
/// address in `id_token_email`, a Go RFC3339Nano `expiry` with a numeric offset.
private let agyStoredToken = #"""
{"token":{"access_token":"ya29.live","token_type":"Bearer","refresh_token":"1//r",
 "expiry":"2026-12-01T15:24:01.138095-06:00","expires_in":3599},
 "auth_method":"consumer","id_token_email":"user@gmail.com"}
"""#

@Test func readsAgyKeychainBlobThroughTheBase64Envelope() throws {
    let creds = try GoogleCredentialStore { keyringBlob(agyStoredToken) }.credentials()
    #expect(creds.count == 1)
    #expect(creds.first?.email == "user@gmail.com")      // from id_token_email, the outer object
    #expect(creds.first?.accessToken == "ya29.live")     // from nested token
    #expect(creds.first?.refreshToken == "1//r")
    #expect(creds.first?.project == nil)                 // consumer login has none
    // 15:24:01.138 at -06:00 == 21:24:01.138Z
    #expect(creds.first?.expiresAt == GoogleCredentialStore.date("2026-12-01T21:24:01.138Z"))
}

@Test func readsThePlainJsonFileFallbackWithoutTheEnvelope() throws {
    let creds = try GoogleCredentialStore { Data(agyStoredToken.utf8) }.credentials()
    #expect(creds.first?.accessToken == "ya29.live")
    #expect(creds.first?.email == "user@gmail.com")
}

@Test func readsTheEnterpriseProjectIdWhenPresent() throws {
    let json = #"{"token":{"access_token":"t","expiry":"2026-12-07T01:00:00Z"},"id_token_email":"e@x.pl","project_id":"my-proj"}"#
    #expect(try GoogleCredentialStore { keyringBlob(json) }.credentials().first?.project == "my-proj")
}

@Test func expiresInIsNotTreatedAsFreshness() throws {
    // A token with no `expiry` but a stale `expires_in` must read as "no expiry
    // known", never now + expires_in — otherwise a days-old token looks fresh.
    let creds = try GoogleCredentialStore { Data(#"{"token":{"access_token":"t","expires_in":3599}}"#.utf8) }.credentials()
    #expect(creds.first?.expiresAt == nil)
}

@Test func parsesRFC3339NanoExpiryWithNineFractionalDigits() {
    let date = GoogleCredentialStore.date("2026-12-01T15:24:01.138095123-06:00")
    #expect(date == GoogleCredentialStore.date("2026-12-01T21:24:01.138Z"))
}

@Test func anExpiredGoogleCredentialIsRecognised() {
    let past = GoogleCredential(email: nil, accessToken: "t", refreshToken: nil,
                                expiresAt: Date(timeIntervalSinceNow: -10), project: nil)
    let future = GoogleCredential(email: nil, accessToken: "t", refreshToken: nil,
                                  expiresAt: Date(timeIntervalSinceNow: 3600), project: nil)
    #expect(past.isExpired())
    #expect(!future.isExpired())
}

@Test func aBlobWithoutAnAccessTokenYieldsNoCredential() throws {
    #expect(try GoogleCredentialStore { Data(#"{"refresh_token":"only"}"#.utf8) }.credentials().isEmpty)
    #expect(try GoogleCredentialStore { Data() }.credentials().isEmpty)
}
