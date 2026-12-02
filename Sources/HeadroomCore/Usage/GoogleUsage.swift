import Foundation

/// Reads the per-model quota that Antigravity (the `agy` CLI, Gemini's Code
/// Assist back end) reports, and turns it into the same `AccountUsage` the
/// panel already draws for Claude and Codex.
///
/// The source is Google's internal Code Assist endpoint
/// `cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary`, the same
/// call `agy` makes. Its JSON is the REST transcoding of the
/// `RetrieveUserQuotaSummaryResponse` proto, so the field names are camelCase
/// and decode straight onto these properties with no key strategy.
///
/// Each `bucket` is one model family's remaining headroom as a FRACTION left
/// (`remainingFraction`, 0…1). The panel speaks in percent USED, so the window
/// carries `(1 - remainingFraction) * 100`. A bucket without a fraction says
/// nothing and is left out rather than drawn at zero — the same rule the other
/// two providers follow for an absent window.
public enum GoogleUsage {
    struct Response: Decodable {
        struct Bucket: Decodable {
            let bucketId: String?
            let displayName: String?
            let window: String?
            let remainingFraction: Double?
            let disabled: Bool?
            let resetTime: String?
        }
        struct Group: Decodable {
            let displayName: String?
            let buckets: [Bucket]?
        }
        struct BankedReset: Decodable {
            let resetId: String?
            let displayLabel: String?
            let expireTime: String?
            let claimable: Bool?
            let remainingCount: Int?
        }
        let buckets: [Bucket]?
        let groups: [Group]?
        let bankedResets: [BankedReset]?
    }

    /// A bucket's label for the tight 60-pt name column.
    ///
    /// Google names the account-level buckets "Weekly Limit Remaining" and
    /// "Five Hour Limit Remaining". The "Remaining" framing clashes with the
    /// percent-USED number the row shows (and with how Claude and Codex read),
    /// and the full phrase overflows the column — so the "… Limit Remaining"
    /// tail is dropped, leaving "Weekly" / "Five Hour". A per-model name like
    /// "Gemini 4 Pro" has no such suffix and is left untouched.
    static func label(_ bucket: Response.Bucket) -> String {
        var name = bucket.displayName ?? bucket.bucketId ?? "Quota"
        for suffix in [" Limit Remaining", " Remaining", " Limit"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
        if let id = bucket.bucketId, !id.isEmpty { return id }
        return "Quota"
    }

    /// A bucket becomes a window only when it is enabled and reports a fraction.
    /// `label` is passed in so the two account windows read "5 hours" / "Week"
    /// like the other providers, while per-model buckets keep their own name.
    /// Fractions outside 0…1 are clamped — the server has been seen to answer a
    /// hair above 1.0 right after a reset.
    static func window(_ bucket: Response.Bucket, label: String) -> LimitWindow? {
        guard bucket.disabled != true, let fraction = bucket.remainingFraction else { return nil }
        let used = (1 - min(max(fraction, 0), 1)) * 100
        return LimitWindow(percent: used, resetsAt: AnthropicUsage.date(bucket.resetTime), label: label)
    }

    /// The buckets that belong to THIS account's own usage — every bucket the
    /// response carries, top-level and grouped, minus the third-party group.
    ///
    /// Antigravity reports a "Claude and GPT models" group (`3p-weekly`,
    /// `3p-5h`) beside "Gemini Models" (`gemini-weekly`, `gemini-5h`), and the
    /// two groups give their buckets the SAME display names. The 3p group is the
    /// Claude/GPT quota reached THROUGH Antigravity, not Gemini usage, and for a
    /// consumer it sits unused at 0%; shown, its 0% bars would masquerade as
    /// Gemini. It is tagged by a `3p-` bucket id, which is how it is dropped.
    static func ownBuckets(_ response: Response) -> [Response.Bucket] {
        let flat = (response.buckets ?? []) + (response.groups ?? []).flatMap { $0.buckets ?? [] }
        return flat.filter { !($0.bucketId?.hasPrefix("3p-") ?? false) }
    }

    public static func parse(_ data: Data, fetchedAt: Date) throws -> AccountUsage {
        let response = try JSONDecoder().decode(Response.self, from: data)
        // Ignore unreadable copies before selecting a window: a disabled or
        // incomplete top-level bucket must not hide a usable grouped copy.
        let buckets = ownBuckets(response).filter {
            $0.disabled != true && $0.remainingFraction != nil
        }

        // The 5-hour window on top and the weekly below — the order Claude Code
        // and Codex use. Each is found by its bucket id, falling back to the
        // `window` field ("5h" / "weekly").
        func index(id: String, window: String) -> Int? {
            buckets.firstIndex { $0.bucketId == id } ?? buckets.firstIndex { $0.window == window }
        }
        let fiveHourAt = index(id: "gemini-5h", window: "5h")
        let weeklyAt = index(id: "gemini-weekly", window: "weekly")
        let session = fiveHourAt.flatMap { window(buckets[$0], label: "5 hours") }
        let weekly = weeklyAt.flatMap { window(buckets[$0], label: "Week") }

        // Anything left — per-model buckets on tiers that report them — lists
        // below, deduplicated, with the two account windows already taken out.
        let taken = Set([fiveHourAt, weeklyAt].compactMap { $0 })
        // A group may repeat an account bucket already selected above. Seed
        // deduplication with those identities so it cannot reappear as scoped.
        var seen = Set(taken.map { buckets[$0].bucketId ?? label(buckets[$0]) })
        var scoped: [LimitWindow] = []
        for (i, bucket) in buckets.enumerated() where !taken.contains(i) {
            guard let w = window(bucket, label: label(bucket)) else { continue }
            if seen.insert(bucket.bucketId ?? w.label).inserted { scoped.append(w) }
        }

        // A response with only the third-party group leaves all three empty, so
        // `windows` is empty and `knownPercent` is nil — no fake 0% Gemini bars.
        return AccountUsage(
            session: session,
            weekly: weekly,
            scoped: scoped,
            fetchedAt: fetchedAt,
            staleness: .fresh,
            // Banked resets are parsed but deliberately not surfaced as a
            // claimable credit yet: a redeem button that cannot redeem is worse
            // than none. Left for a later pass.
            resets: nil
        )
    }
}
