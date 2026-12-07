import Foundation

/// The plan a cell names under its address: "Ultra", "Enterprise", "Plus",
/// "Google AI Ultra".
///
/// Only what the provider itself says, in its own words where it has them. A
/// name made up from a rate-limit tier would go stale the day the plans are
/// renamed — Anthropic already calls one tier something other than its id.
public enum PlanName {
    /// What the panel shows for this account, or `nil` when nothing is known.
    /// A Codex sign-in carries its plan in the token, so there is always
    /// something to fall back on; the others learn theirs after a reading.
    public static func text(for account: Account) -> String? {
        switch account.provider {
        case .anthropic, .google: account.planName
        case .openai: account.planName ?? codex(account.plan)
        }
    }

    /// The line under the address: the plan, then the workspace label when the
    /// address is connected more than once. A Codex workspace with no name is
    /// labelled by its plan — "team", or "team · 1a2b3c" when two share it —
    /// and the line does not say the plan twice.
    public static func caption(for account: Account, workspaceLabel: String?) -> String? {
        guard let plan = text(for: account) else { return workspaceLabel }
        guard let label = workspaceLabel else { return plan }
        for named in [account.plan, plan].compactMap({ $0?.lowercased() }) {
            if label.lowercased() == named { return plan }
            let prefix = named + " · "
            if label.lowercased().hasPrefix(prefix) {
                return "\(plan) · \(label.dropFirst(prefix.count))"
            }
        }
        return "\(plan) · \(label)"
    }

    /// Anthropic names some plans itself, in the profile's `plan_display_name`
    /// — the name Claude Code shows. The organisation's type covers the rest:
    /// an Enterprise seat comes back without a display name.
    static func anthropic(displayName: String?, organizationType: String?) -> String? {
        if let name = shown(displayName) { return name }
        switch organizationType {
        case "claude_enterprise": return "Enterprise"
        case "claude_team": return "Team"
        case "claude_max": return "Max"
        case "claude_pro": return "Pro"
        default: return nil
        }
    }

    /// Codex's `chatgpt_plan_type`, lower case. The sign-in token says "edu"
    /// where the usage endpoint says "education".
    static func codex(_ planType: String?) -> String? {
        guard let raw = planType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else { return nil }
        if raw == "edu" || raw == "education" { return "Edu" }
        return shown(raw.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " "))
    }

    /// Code Assist reports a Google One subscription as the paid tier, by its
    /// own name. Without one, the free tier is named after the product
    /// ("Antigravity"), which says nothing a cell under that heading does not.
    static func google(paidTier: String?, currentTier: String?) -> String? {
        if let name = shown(paidTier) { return name }
        return currentTier == "free-tier" ? "Free" : nil
    }

    /// A provider's name for its plan, when it is one short line of text.
    static func shown(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...40).contains(name.count),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return name
    }
}
