import Testing
import Foundation
@testable import HeadroomCore

private func googleFixture() throws -> Data {
    let url = Bundle.module.url(forResource: "Fixtures/google_quota", withExtension: "json")
    return try Data(contentsOf: #require(url))
}

@Test func userAgentCarriesTheCliProductPath() {
    // Without `/cli/`, daily-cloudcode-pa hides the whole Gemini Models group.
    #expect(HeadroomConstants.googleUserAgent.hasPrefix("antigravity/cli/"))
}

@Test func mapsGeminiFiveHourToTopAndWeeklyToBottom() throws {
    // The real two-group response: the Gemini five-hour window reads on top
    // ("5 hours"), the weekly below ("Week") — the Claude/Codex layout — and
    // the third-party "Claude and GPT models" group is excluded entirely.
    let usage = try GoogleUsage.parse(googleFixture(), fetchedAt: Date())
    #expect(usage.windows.map(\.label) == ["5 hours", "Week"])
    #expect(usage.session?.label == "5 hours")
    #expect(usage.weekly?.label == "Week")
    // 0.65 remaining -> 35% used; 0.85 remaining -> 15% used.
    #expect(usage.session.map { Int($0.percent) } == 35)
    #expect(usage.weekly.map { Int($0.percent) } == 15)
    #expect(usage.scoped.isEmpty)
    #expect(usage.session?.resetsAt == AnthropicUsage.date("2026-12-02T00:39:02Z"))
    #expect(usage.weekly?.resetsAt == AnthropicUsage.date("2026-12-08T06:10:57Z"))
}

@Test func worstPercentDrivesTheMenuBarForGoogle() throws {
    let usage = try GoogleUsage.parse(googleFixture(), fetchedAt: Date())
    #expect(usage.worstPercent == 35)   // the five-hour window is the fuller one
    #expect(usage.knownPercent == 35)
}

@Test func aResponseWithOnlyThirdPartyBucketsShowsNothing() throws {
    // Claude/GPT-via-Antigravity only, all unused: it must NOT masquerade as
    // Gemini usage sitting at 0%.
    let data = Data(#"""
    {"groups":[{"displayName":"Claude and GPT models","buckets":[
        {"bucketId":"3p-weekly","window":"weekly","remainingFraction":1},
        {"bucketId":"3p-5h","window":"5h","remainingFraction":1}]}]}
    """#.utf8)
    let usage = try GoogleUsage.parse(data, fetchedAt: Date())
    #expect(usage.windows.isEmpty)
    #expect(usage.knownPercent == nil)
}

@Test func anEmptyQuotaResponseIsNoWindowsRatherThanZeroes() throws {
    let usage = try GoogleUsage.parse(Data("{}".utf8), fetchedAt: Date())
    #expect(usage.windows.isEmpty)
    #expect(usage.knownPercent == nil)
}

@Test func perModelBucketsListBelowWithTrimmedLabels() throws {
    // Tiers that report per-model buckets (no gemini-5h/gemini-weekly ids) list
    // them as scoped rows; "… Limit Remaining" is trimmed, model names kept,
    // a fraction above 1.0 is clamped, disabled/unknown buckets dropped.
    let data = Data(#"""
    {"buckets":[{"displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.0},
                {"displayName":"Gemini 4 Pro","remainingFraction":0.5},
                {"displayName":"Over","remainingFraction":1.01},
                {"displayName":"Off","remainingFraction":0.2,"disabled":true}]}
    """#.utf8)
    let usage = try GoogleUsage.parse(data, fetchedAt: Date())
    // "Weekly Limit Remaining" has window "weekly" -> it fills the weekly slot.
    #expect(usage.weekly?.label == "Week")
    #expect(usage.weekly.map { Int($0.percent) } == 100)
    #expect(usage.scoped.map(\.label) == ["Gemini 4 Pro", "Over"])
    #expect(usage.scoped.map { Int($0.percent) } == [50, 0])
}

@Test func repeatedAccountBucketsAppearOnlyOnce() throws {
    let bucket = #"{"bucketId":"gemini-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":0.65,"resetTime":"2026-12-02T00:39:02Z"}"#
    let data = Data("{\"buckets\":[\(bucket)],\"groups\":[{\"buckets\":[\(bucket)]}]}".utf8)
    let usage = try GoogleUsage.parse(data, fetchedAt: Date())
    #expect(usage.windows.count == 1)
    #expect(usage.session?.label == "5 hours")
    #expect(usage.session.map { Int($0.percent) } == 35)
    #expect(usage.session?.resetsAt == AnthropicUsage.date("2026-12-02T00:39:02Z"))
    #expect(usage.scoped.isEmpty)
}

@Test func unreadableAccountCopyDoesNotHideValidGroupedWindow() throws {
    for unreadable in [#""disabled":true,"remainingFraction":0.1"#, #""disabled":false"#] {
        let data = Data("""
        {"buckets":[{"bucketId":"gemini-weekly","window":"weekly",\(unreadable)}],
         "groups":[{"buckets":[{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.85}]}]}
        """.utf8)
        let usage = try GoogleUsage.parse(data, fetchedAt: Date())
        #expect(usage.windows.count == 1)
        #expect(usage.weekly?.label == "Week")
        #expect(usage.weekly.map { Int($0.percent) } == 15)
        #expect(usage.scoped.isEmpty)
    }
}

@Test func fallbackWindowWithoutBucketIdAlsoDeduplicates() throws {
    let bucket = #"{"displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.5}"#
    let data = Data("{\"buckets\":[\(bucket)],\"groups\":[{\"buckets\":[\(bucket)]}]}".utf8)
    let usage = try GoogleUsage.parse(data, fetchedAt: Date())
    #expect(usage.windows.map(\.label) == ["Week"])
    #expect(usage.weekly?.percent == 50)
    #expect(usage.scoped.isEmpty)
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
