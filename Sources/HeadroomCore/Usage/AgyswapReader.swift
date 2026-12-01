import Foundation

/// Reads every Antigravity account's Gemini usage from `agyswap`, when the user
/// has it installed. `agyswap` owns the multi-account store and the token
/// refresh, so Headroom holds no Google token or secret for these rows — it
/// only reads quota numbers.
///
/// Per refresh, in order:
///  1. Run `agyswap list --json`: it refreshes every account and prints the
///     readings. A GUI app does not inherit a shell `PATH`, so the binary is
///     looked for at the usual install locations, not by bare name.
///  2. If the binary is not found, read `~/.agyswap/usage.json`, the cache
///     `agyswap`'s own TUI keeps up to date — older, but token-free and with no
///     dependency on spawning anything.
///
/// Nothing found at all → no entries, and the caller (`GoogleUsageClient` /
/// `AppModel`) falls back to the single-login keychain reader. The result is
/// cached for `ttl`, so a poll that asks per account runs `agyswap` once, not
/// once per account.
public actor AgyswapReader {
    public static let shared = AgyswapReader()

    private let home: URL
    private let ttl: TimeInterval
    private var cached: (at: Date, entries: [AgyswapUsage.Entry])?

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, ttl: TimeInterval = 60) {
        self.home = home
        self.ttl = ttl
    }

    /// Every Antigravity account `agyswap` knows, with usage. Served from the
    /// cache while it is younger than `ttl`.
    public func entries() -> [AgyswapUsage.Entry] {
        if let cached, Date().timeIntervalSince(cached.at) < ttl { return cached.entries }
        let entries = load()
        cached = (Date(), entries)
        return entries
    }

    /// The reading for one address, or nil when `agyswap` has nothing for it.
    public func entry(email: String) -> AgyswapUsage.Entry? {
        entries().first { $0.email.caseInsensitiveCompare(email) == .orderedSame }
    }

    /// Capture the account `agy` is currently signed into (`agyswap add`) so it
    /// joins the multi-account list — the login was minted by Antigravity's own
    /// client, so its quota pool is the one `agy` shows. For a second account,
    /// sign `agy` into it and capture again. The cache is dropped so the next
    /// read reflects the new account. Returns false when `agyswap` is not
    /// installed, so the caller can fall back to the keychain import.
    @discardableResult
    public func capture() -> Bool {
        guard let path = binaryPath() else { return false }
        _ = run(path, arguments: ["add"])
        cached = nil
        return true
    }

    private func load() -> [AgyswapUsage.Entry] {
        if let path = binaryPath(),
           let data = run(path, arguments: ["list", "--json"]),
           let parsed = try? AgyswapUsage.parseList(data, fetchedAt: Date()),
           !parsed.isEmpty {
            return parsed
        }
        let cacheFile = home.appendingPathComponent(".agyswap/usage.json")
        if let data = try? Data(contentsOf: cacheFile),
           let parsed = try? AgyswapUsage.parseCache(data, now: Date()),
           !parsed.isEmpty {
            return parsed
        }
        return []
    }

    /// The usual install locations, since a menu-bar app's `PATH` is just the
    /// system defaults — `uv tool`/`pipx` land in `~/.local/bin`, Homebrew in
    /// `/opt/homebrew` (Apple silicon) or `/usr/local` (Intel).
    private func binaryPath() -> String? {
        let candidates = [
            home.appendingPathComponent(".local/bin/agyswap").path,
            "/opt/homebrew/bin/agyswap",
            "/usr/local/bin/agyswap",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Run the binary and return its stdout. Bounded: `agyswap` times out each
    /// account at 20s and fetches them in parallel, so ~30s is a safe ceiling; a
    /// hung process is terminated rather than hanging the poll. The output is
    /// small (a few accounts), so reading after the process exits does not
    /// deadlock on a full pipe buffer.
    private func run(_ path: String, arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning, Date() < deadline { usleep(100_000) }
        if process.isRunning { process.terminate() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return data.isEmpty ? nil : data
    }
}
