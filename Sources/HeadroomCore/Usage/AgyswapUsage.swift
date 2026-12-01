import Foundation

/// Turns `agyswap`'s quota output into the `AccountUsage` the panel draws.
///
/// `agyswap` is a third-party multi-account switcher for the Antigravity CLI.
/// Where `GoogleCredentialStore` reads the single login `agy` holds in the
/// keychain, `agyswap` keeps every account's token in its own store and
/// refreshes them itself — so reading its output gives EVERY Antigravity
/// account's Gemini usage at once, already fresh, with no token or secret
/// handled here.
///
/// Two shapes are parsed, same pool list inside both:
///  - `agyswap list --json` → `{ "version": 1, "accounts": [ { email, active,
///    disabled, error, stale, pools: [...] } ] }`
///  - `~/.agyswap/usage.json` (its cache) → `{ "<email>": { fetched_at, pools:
///    [...] } }`
///
/// A pool is `{ group, window, used, reset }`, where `group` is "Gemini" or
/// "Claude/GPT", `window` is "5h" or "weekly", `used` is a 0…1 FRACTION (not a
/// percent), and `reset` is an ISO-8601 instant or null.
public enum AgyswapUsage {
    /// One account's reading: its address, whether it is the keychain-active
    /// login, and the usage mapped the way the panel draws it.
    public struct Entry: Equatable, Sendable {
        public let email: String
        public let active: Bool
        public let usage: AccountUsage
    }

    struct Pool: Decodable {
        let group: String?
        let window: String?
        let used: Double?
        let reset: String?
    }

    /// The `agyswap list --json` envelope.
    struct ListEnvelope: Decodable {
        struct Account: Decodable {
            let email: String?
            let active: Bool?
            let disabled: Bool?
            let error: String?
            let stale: Bool?
            let pools: [Pool]?
        }
        let accounts: [Account]?
    }

    /// Parse `agyswap list --json`. An account that is disabled or whose fetch
    /// errored carries nothing known and is dropped — never a 0% row standing in
    /// for a failed read. An account `agyswap` served from its own cache
    /// (`stale: true`) is marked `cached`, so the row says so.
    public static func parseList(_ data: Data, fetchedAt: Date) throws -> [Entry] {
        let envelope = try JSONDecoder().decode(ListEnvelope.self, from: data)
        return (envelope.accounts ?? []).compactMap { account in
            guard let email = account.email, account.disabled != true, account.error == nil else { return nil }
            let staleness: Staleness = account.stale == true ? .cached(since: fetchedAt) : .fresh
            return entry(
                email: email,
                active: account.active == true,
                pools: account.pools ?? [],
                fetchedAt: fetchedAt,
                staleness: staleness
            )
        }
    }

    /// Parse `~/.agyswap/usage.json`, the cache keyed by email. An entry with no
    /// pools (only a `retry_at` after a failed fetch with nothing cached before)
    /// is skipped. Older than a poll interval reads as `cached`, not `fresh`.
    public static func parseCache(_ data: Data, now: Date) throws -> [Entry] {
        struct CacheEntry: Decodable {
            let fetchedAt: String?
            let pools: [Pool]?
            enum CodingKeys: String, CodingKey {
                case fetchedAt = "fetched_at"
                case pools
            }
        }
        let map = try JSONDecoder().decode([String: CacheEntry].self, from: data)
        return map.compactMap { email, cached -> Entry? in
            guard let pools = cached.pools, !pools.isEmpty else { return nil }
            let fetchedAt = cached.fetchedAt.flatMap(GoogleCredentialStore.date) ?? now
            let staleness: Staleness = now.timeIntervalSince(fetchedAt) > 150 ? .cached(since: fetchedAt) : .fresh
            return entry(email: email, active: false, pools: pools, fetchedAt: fetchedAt, staleness: staleness)
        }
        .sorted { $0.email.lowercased() < $1.email.lowercased() }
    }

    /// Only the "Gemini" group is the account's own Gemini usage. "Claude/GPT"
    /// is the third-party models reached THROUGH Antigravity (unused, at 0% for
    /// a consumer) and is dropped — the same cut `GoogleUsage` makes against the
    /// `3p-*` buckets. The 5-hour window goes on top and the weekly below, the
    /// order Claude Code and Codex use.
    private static func entry(
        email: String,
        active: Bool,
        pools: [Pool],
        fetchedAt: Date,
        staleness: Staleness
    ) -> Entry {
        let gemini = pools.filter { ($0.group ?? "").caseInsensitiveCompare("Gemini") == .orderedSame }
        let usage = AccountUsage(
            session: window(gemini.first { $0.window == "5h" }, label: "5 hours"),
            weekly: window(gemini.first { $0.window == "weekly" }, label: "Week"),
            scoped: [],
            fetchedAt: fetchedAt,
            staleness: staleness,
            resets: nil
        )
        return Entry(email: email, active: active, usage: usage)
    }

    /// `agyswap` reports `used` as a 0…1 fraction already; the panel speaks in
    /// percent. Clamped, as the upstream fraction has been seen a hair over 1.0
    /// right after a reset.
    private static func window(_ pool: Pool?, label: String) -> LimitWindow? {
        guard let pool, let used = pool.used else { return nil }
        return LimitWindow(
            percent: min(max(used, 0), 1) * 100,
            resetsAt: pool.reset.flatMap(GoogleCredentialStore.date),
            label: label
        )
    }
}
