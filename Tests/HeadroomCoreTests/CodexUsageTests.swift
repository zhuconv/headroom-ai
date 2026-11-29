import Testing
import Foundation
@testable import HeadroomCore

private func codexFixture() throws -> Data {
    let url = Bundle.module.url(forResource: "Fixtures/codex_usage", withExtension: "json")
    return try Data(contentsOf: #require(url))
}

@Test func parsesBothCodexWindows() throws {
    let result = try CodexUsage.parse(codexFixture(), fetchedAt: Date())
    #expect(result.usage.session?.percent == 100)
    #expect(result.usage.weekly?.percent == 16)
    #expect(result.usage.scoped.isEmpty)
    #expect(result.usage.windows.map(\.label) == ["5 hours", "Week"])
}

@Test func aWeeklyOnlyCodexPrimaryWindowIsLabelledByItsDuration() throws {
    let data = Data(#"{"rate_limit":{"primary_window":{"used_percent":84,"limit_window_seconds":604800,"reset_at":1800000000},"secondary_window":null},"rate_limit_reset_credits":{"available_count":1}}"#.utf8)
    let usage = try CodexUsage.parse(data, fetchedAt: Date(timeIntervalSince1970: 1799990000)).usage
    #expect(usage.windows.map(\.label) == ["Week"])
    #expect(usage.windows.first?.percent == 84)
    #expect(usage.windows.first?.resetsAt == Date(timeIntervalSince1970: 1800000000))
    #expect(usage.resets?.clears == ["Week"])
    #expect(ResetLine.confirmation(for: try #require(usage.resets), usage: usage) == "Reset Week (84%)? 1 left")
    #expect(usage.applyingReset(clearing: ["Week"], remaining: nil).windows.first?.percent == 0)
}

@Test func codexLabelsBothPositionsFromDurationWithoutMovingReadings() throws {
    let data = Data(#"{"rate_limit":{"primary_window":{"used_percent":84,"limit_window_seconds":604800},"secondary_window":{"used_percent":31,"limit_window_seconds":18000}}}"#.utf8)
    let usage = try CodexUsage.parse(data, fetchedAt: Date()).usage
    #expect(usage.windows.map(\.label) == ["Week", "5 hours"])
    #expect(usage.windows.map(\.percent) == [84, 31])
}

@Test func otherCodexDurationsAndResetLabelsStayConsistent() throws {
    let data = Data(#"{"rate_limit":{"primary_window":{"used_percent":1,"limit_window_seconds":2592000}},"rate_limit_reset_credits":{"available_count":1}}"#.utf8)
    let usage = try CodexUsage.parse(data, fetchedAt: Date()).usage
    #expect(usage.windows.first?.label == "30 days")
    #expect(usage.resets?.clears == ["30 days"])
    #expect(usage.applyingReset(clearing: ["30 days"], remaining: nil).windows.first?.percent == 0)
}

@Test func missingOrMalformedCodexDurationsKeepLegacyFallbackWithoutLosingUsage() throws {
    for field in ["", #", "limit_window_seconds":null"#, #", "limit_window_seconds":"bad"#,
                  #", "limit_window_seconds":0"#, #", "limit_window_seconds":-1"#] {
        let data = Data((#"{"rate_limit":{"primary_window":{"used_percent":30"# + field + "}}}").utf8)
        let usage = try CodexUsage.parse(data, fetchedAt: Date()).usage
        #expect(usage.windows.first?.percent == 30)
        #expect(usage.windows.first?.label == "5 hours")
    }
}

@Test func convertsTheEpochToADate() throws {
    let result = try CodexUsage.parse(codexFixture(), fetchedAt: Date())
    #expect(result.usage.session?.resetsAt == Date(timeIntervalSince1970: 1_788_548_409))
}

@Test func extractsTheEmailAndPlan() throws {
    let result = try CodexUsage.parse(codexFixture(), fetchedAt: Date())
    #expect(result.email == "account@example.com")
    #expect(result.plan == "team")
}

/// See `anEmptyResponseGivesNoWindowsAtAll` — an absent window is absent, not
/// a window sitting at zero.
@Test func aMissingRateLimitSectionGivesNoWindowsAtAll() throws {
    let result = try CodexUsage.parse(Data(#"{"email":"a@b.pl"}"#.utf8), fetchedAt: Date())
    #expect(result.usage.session == nil)
    #expect(result.usage.weekly == nil)
    #expect(result.usage.windows.isEmpty)
    #expect(result.usage.knownPercent == nil)
}
