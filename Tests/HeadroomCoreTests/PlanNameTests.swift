import Foundation
import Testing
@testable import HeadroomCore

// Guards against: a cell that names no plan or the wrong one, a plan said
// twice beside a workspace label, a plan question sent with every reading,
// and a plan answer that writes an older copy of the account over a sign-in.

private func mockSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockProtocol.self]
    return URLSession(configuration: configuration)
}

private func profile(organization: String) -> Data {
    Data(#"{"account": {"email": "a@b.pl"}, "organization": \#(organization)}"#.utf8)
}

extension NetworkTests {
    @Suite struct PlanNameNetworkTests {
        /// Anthropic's own name where it gives one, the organisation's type
        /// where it does not, and a name of the wrong shape never costs the
        /// sign-in.
        @Test func anthropicProfileNamesThePlan() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            let client = AnthropicProfileClient(session: mockSession())
            let cases: [(String, String?)] = [
                (#"{"organization_type": "claude_max", "rate_limit_tier": "default_claude_max_20x", "plan_display_name": "Ultra"}"#, "Ultra"),
                (#"{"organization_type": "claude_enterprise", "rate_limit_tier": "default_claude_max_5x"}"#, "Enterprise"),
                (#"{"organization_type": "claude_pro", "plan_display_name": 42}"#, "Pro"),
                (#"{"organization_type": "api"}"#, nil),
            ]
            for (organization, expected) in cases {
                MockProtocol.response = (200, profile(organization: organization))
                let answer = try await client.fetch(accessToken: "tok")
                #expect(answer.email == "a@b.pl")
                #expect(answer.planName == expected)
            }
        }

        /// A Google One subscription is Code Assist's paid tier, by name; the
        /// free tier is only "Free".
        @Test func codeAssistNamesTheGooglePlan() async throws {
            MockProtocol.reset()
            defer { MockProtocol.reset() }
            let client = GoogleUsageClient(session: mockSession(), store: GoogleCredentialStore(read: { nil }))
            let account = Account(provider: .google, email: "a@b.pl", accessToken: "tok", expiresAt: .distantFuture)
            let cases: [(String, String?)] = [
                (#"{"currentTier": {"id": "free-tier", "name": "Antigravity"}, "paidTier": {"id": "g1-ultra-tier", "name": "Google AI Ultra"}}"#, "Google AI Ultra"),
                (#"{"currentTier": {"id": "free-tier", "name": "Antigravity"}}"#, "Free"),
                (#"{"currentTier": {"id": "standard-tier", "name": "Antigravity"}}"#, nil),
            ]
            for (body, expected) in cases {
                MockProtocol.response = (200, Data(body.utf8))
                #expect(try await client.planName(account: account) == expected)
                #expect(MockProtocol.lastURL == HeadroomConstants.googleLoadCodeAssistURL)
            }
        }
    }
}

/// Codex keeps its plan in the sign-in token as an id, and a cell that read
/// "Self Serve Business Prolite" was too long to take in at a glance. The name
/// leaves out how the plan is billed; the token and the usage endpoint
/// disagree on how to spell the education plan.
@Test func codexPlanReadsAsItsName() {
    let ids = ["plus", "pro", "prolite", "promax", "team", "self_serve_business_prolite",
               "self_serve_business_usage_based", "ent26", "enterprise_cbp_automation",
               "edu", "education", "edu_plus", nil]
    let names = ids.map { PlanName.text(for: Account(provider: .openai, email: "a@b.pl", plan: $0)) }
    #expect(names == ["Plus", "Pro", "Pro Lite", "Pro Max", "Team", "Business Pro Lite",
                      "Business", "Enterprise", "Enterprise",
                      "Edu", "Edu", "Edu Plus", nil])
}

/// One line under the address: the plan, then the workspace label only for
/// what it adds. A Codex workspace without a name is labelled by its plan.
@Test func captionSaysThePlanOnce() {
    let claude = Account(provider: .anthropic, email: "a@b.pl", planName: "Ultra")
    let codex = Account(provider: .openai, email: "a@b.pl", plan: "team")
    #expect(PlanName.caption(for: claude, workspaceLabel: nil) == "Ultra")
    #expect(PlanName.caption(for: claude, workspaceLabel: "Acme") == "Ultra · Acme")
    #expect(PlanName.caption(for: codex, workspaceLabel: "team") == "Team")
    #expect(PlanName.caption(for: codex, workspaceLabel: "team · 1a2b3c") == "Team · 1a2b3c")
    #expect(PlanName.caption(for: Account(provider: .google, email: "a@b.pl"), workspaceLabel: "x") == "x")
    #expect(PlanName.caption(for: Account(provider: .google, email: "a@b.pl"), workspaceLabel: nil) == nil)
}

private struct GoodReading: UsageProvider {
    func fetch(account: Account) async throws -> AccountUsage {
        AccountUsage(session: LimitWindow(percent: 1, resetsAt: nil, label: "5 hours"), weekly: nil,
                     scoped: [], fetchedAt: Date(), staleness: .fresh)
    }
}

private actor ScriptedPlans: PlanReporting {
    private var answers: [Result<String?, Error>]
    private let duringAsk: @Sendable () throws -> Void
    private(set) var asked = 0

    init(_ answers: [Result<String?, Error>], duringAsk: @escaping @Sendable () throws -> Void = {}) {
        self.answers = answers
        self.duringAsk = duringAsk
    }

    func planName(account: Account) async throws -> String? {
        asked += 1
        try duringAsk()
        // More asks than answers is the failure under test, not a crash.
        guard !answers.isEmpty else { throw URLError(.unknown) }
        return try answers.removeFirst().get()
    }
}

private actor ManualClock {
    private var now = Date(timeIntervalSince1970: 2_000_000_000)
    func reading() -> Date { now }
    func advance(by interval: TimeInterval) { now = now.addingTimeInterval(interval) }
}

private func signedIn(planName: String? = nil) -> Account {
    Account(provider: .anthropic, email: "a@b.pl", accessToken: "tok", refreshToken: "ref",
            expiresAt: .distantFuture, organizationUUID: "o-1", planName: planName)
}

/// Asked after a good reading, then not again for a day, however often the
/// account is read; the next day's answer replaces the name.
@Test func thePlanIsAskedOnceADay() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    try store.upsert(signedIn())
    let plans = ScriptedPlans([.success("Max"), .success("Ultra")])
    let clock = ManualClock()
    let poller = Poller(store: store, providers: [.anthropic: GoodReading()],
                        plans: [.anthropic: plans], clock: { await clock.reading() })

    _ = await poller.refresh(account: signedIn())
    #expect(try store.load()[0].planName == "Max")
    await clock.advance(by: 23 * 3600)
    _ = await poller.refresh(account: try store.load()[0])
    #expect(await plans.asked == 1)
    await clock.advance(by: 3600)
    _ = await poller.refresh(account: try store.load()[0])
    #expect(await plans.asked == 2)
    #expect(try store.load()[0].planName == "Ultra")
}

/// An ask that fails leaves the stored name, and is tried again an hour later
/// rather than a day.
@Test func anUnansweredPlanAskKeepsTheNameAndRetriesHourly() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    try store.upsert(signedIn(planName: "Max"))
    let plans = ScriptedPlans([.failure(URLError(.notConnectedToInternet)), .success("Ultra")])
    let clock = ManualClock()
    let poller = Poller(store: store, providers: [.anthropic: GoodReading()],
                        plans: [.anthropic: plans], clock: { await clock.reading() })

    _ = await poller.refresh(account: try store.load()[0])
    #expect(try store.load()[0].planName == "Max")
    await clock.advance(by: 1800)
    _ = await poller.refresh(account: try store.load()[0])
    #expect(await plans.asked == 1)
    await clock.advance(by: 1800)
    _ = await poller.refresh(account: try store.load()[0])
    #expect(await plans.asked == 2)
    #expect(try store.load()[0].planName == "Ultra")
}

/// The plan is learned across a network call; tokens a sign-in stored
/// meanwhile must survive the write.
@Test func learningThePlanKeepsNewerTokens() async throws {
    let store = AccountStore(secrets: InMemorySecretStore())
    try store.upsert(signedIn())
    let plans = ScriptedPlans([.success("Ultra")], duringAsk: {
        var again = try store.load()[0]
        again.accessToken = "fresh"
        try store.update(again)
    })
    let poller = Poller(store: store, providers: [.anthropic: GoodReading()], plans: [.anthropic: plans])

    _ = await poller.refresh(account: signedIn())

    let saved = try store.load()[0]
    #expect(saved.accessToken == "fresh")
    #expect(saved.planName == "Ultra")
}
