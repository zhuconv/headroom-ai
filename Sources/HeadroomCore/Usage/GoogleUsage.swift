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

    /// A single bucket becomes a window only when it is enabled and actually
    /// reports a fraction. Fractions outside 0…1 are clamped — the server has
    /// been seen to answer a hair above 1.0 right after a reset.
    static func window(_ bucket: Response.Bucket) -> LimitWindow? {
        guard bucket.disabled != true, let fraction = bucket.remainingFraction else { return nil }
        let used = (1 - min(max(fraction, 0), 1)) * 100
        return LimitWindow(
            percent: used,
            resetsAt: AnthropicUsage.date(bucket.resetTime),
            label: label(bucket)
        )
    }

    /// All the buckets the response carries, top-level and grouped alike, in a
    /// stable order and with duplicates (same label) collapsed to the first —
    /// a group often repeats a top-level bucket.
    static func windows(from response: Response) -> [LimitWindow] {
        let flat = (response.buckets ?? []) + (response.groups ?? []).flatMap { $0.buckets ?? [] }
        var seen = Set<String>()
        var windows: [LimitWindow] = []
        for bucket in flat {
            guard let window = window(bucket) else { continue }
            if seen.insert(window.label).inserted { windows.append(window) }
        }
        return windows
    }

    public static func parse(_ data: Data, fetchedAt: Date) throws -> AccountUsage {
        let response = try JSONDecoder().decode(Response.self, from: data)
        // Google has no 5-hour/weekly split the way the others do; every bucket
        // is its own scoped window. `session`/`weekly` stay nil, so the row and
        // the menu-bar metric read exactly these.
        return AccountUsage(
            session: nil,
            weekly: nil,
            scoped: windows(from: response),
            fetchedAt: fetchedAt,
            staleness: .fresh,
            // Banked resets are reported here but deliberately not surfaced as a
            // claimable credit yet: claiming one goes through a separate
            // endpoint with its own risks, and a redeem button that cannot
            // actually redeem is worse than none. Left for a later pass.
            resets: nil
        )
    }
}
