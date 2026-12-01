import Testing
import Foundation
@testable import HeadroomCore

private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json")))
}

@Test func parseListMapsEveryAccountGeminiOnlyFiveHourFirst() throws {
    let entries = try AgyswapUsage.parseList(fixture("agyswap_list"), fetchedAt: Date())
    // Two readable accounts, in order; the errored (c) and disabled (d) are dropped.
    #expect(entries.map(\.email) == ["a@gmail.com", "b@gmail.com"])
    let a = entries[0]
    #expect(a.active)
    // Gemini only — the Claude/GPT group a also carries is excluded.
    #expect(a.usage.windows.map(\.label) == ["5 hours", "Week"])
    #expect(a.usage.session.map { Int($0.percent) } == 35)   // 0.351 used
    #expect(a.usage.weekly.map { Int($0.percent) } == 15)    // 0.15 used
    #expect(a.usage.session?.resetsAt == GoogleCredentialStore.date("2026-12-02T00:39:02+00:00"))
    #expect(a.usage.weekly?.resetsAt == GoogleCredentialStore.date("2026-12-08T06:10:57+00:00"))
}

@Test func parseListMarksAgyswapCachedReadingsStale() throws {
    let entries = try AgyswapUsage.parseList(fixture("agyswap_list"), fetchedAt: Date())
    let a = try #require(entries.first { $0.email == "a@gmail.com" })
    let b = try #require(entries.first { $0.email == "b@gmail.com" })
    #expect(a.usage.staleness == .fresh)        // stale: false
    if case .cached = b.usage.staleness {} else { Issue.record("b should be cached (stale: true)") }
    #expect(!b.active)
    #expect(b.usage.session.map { Int($0.percent) } == 80)
    #expect(b.usage.weekly.map { Int($0.percent) } == 60)
}

@Test func erroredAndDisabledAccountsShowNothingNotZero() throws {
    let entries = try AgyswapUsage.parseList(fixture("agyswap_list"), fetchedAt: Date())
    // c (error) and d (disabled) must not appear at all — never a 0% stand-in.
    #expect(!entries.contains { $0.email == "c@gmail.com" || $0.email == "d@gmail.com" })
}

@Test func parseCacheIsKeyedByEmailAndSkipsPoollessEntries() throws {
    // `now` well after the cache's fetched_at -> the reading reads as cached.
    let now = GoogleCredentialStore.date("2026-12-01T22:00:00+00:00")!
    let entries = try AgyswapUsage.parseCache(fixture("agyswap_usage_cache"), now: now)
    // z@ has only a retry_at, no pools -> dropped. a@ remains.
    #expect(entries.map(\.email) == ["a@gmail.com"])
    let a = entries[0]
    #expect(a.usage.windows.map(\.label) == ["5 hours", "Week"])
    #expect(a.usage.session.map { Int($0.percent) } == 35)
    #expect(a.usage.weekly.map { Int($0.percent) } == 15)
    if case .cached(let since) = a.usage.staleness {
        #expect(since == GoogleCredentialStore.date("2026-12-01T21:40:00+00:00"))
    } else {
        Issue.record("an old cache entry should read as cached")
    }
}

@Test func parseCacheIsFreshWhenRecentlyFetched() throws {
    // `now` within a poll interval of fetched_at -> fresh, not cached.
    let now = GoogleCredentialStore.date("2026-12-01T21:40:30+00:00")!
    let entries = try AgyswapUsage.parseCache(fixture("agyswap_usage_cache"), now: now)
    #expect(entries.first?.usage.staleness == .fresh)
}

@Test func anEmptyListShowsNothing() throws {
    let entries = try AgyswapUsage.parseList(Data(#"{"version":1,"accounts":[]}"#.utf8), fetchedAt: Date())
    #expect(entries.isEmpty)
}

@Test func menuBarUsesTheFullerGeminiWindow() throws {
    let entries = try AgyswapUsage.parseList(fixture("agyswap_list"), fetchedAt: Date())
    // a: 5h 35% is fuller than weekly 15%.
    #expect(entries[0].usage.knownPercent == entries[0].usage.session?.percent)
}
