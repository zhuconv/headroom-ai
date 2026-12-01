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

// MARK: - Credential blob

@Test func readsASingleGoogleCredentialBlob() throws {
    let blob = Data(#"""
    {"access_token":"ya29.live","refresh_token":"1//r","email":"user@gmail.com",
     "project":"proj-1","expiry_date":1796170613000}
    """#.utf8)
    let store = GoogleCredentialStore { blob }
    let creds = try store.credentials()
    #expect(creds.count == 1)
    #expect(creds.first?.email == "user@gmail.com")
    #expect(creds.first?.project == "proj-1")
    #expect(creds.first?.accessToken == "ya29.live")
    #expect(creds.first?.expiresAt == Date(timeIntervalSince1970: 1796170613))
}

@Test func readsAMapOfGoogleCredentialsKeyedByEmail() throws {
    let blob = Data(#"""
    {"accounts":{"a@x.pl":{"access_token":"t1","email":"a@x.pl"},
                 "b@x.pl":{"access_token":"t2","email":"b@x.pl"}}}
    """#.utf8)
    let creds = try GoogleCredentialStore { blob }.credentials()
    #expect(Set(creds.map { $0.email ?? "" }) == ["a@x.pl", "b@x.pl"])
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
    let creds = try GoogleCredentialStore { Data(#"{"refresh_token":"only"}"#.utf8) }.credentials()
    #expect(creds.isEmpty)
}
