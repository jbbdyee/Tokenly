import CoreFoundation
import Foundation

// The SDK process boundary never reads or stores authentication directly.
protocol ClaudeUsageRunning {
    func getUsage() async throws -> Data
}

enum ClaudeUsageRunnerError: Error, Equatable {
    case authenticationRequired
    case permissionDenied
    case rateLimited
    case timeout
    /// DNS, connection reset/refused, fetch failure or the helper's own deadline: retried with backoff.
    case network
    case unavailable
    case incompatibleSDK
    case sdkFailure
    case transport
    case inProgress
    case unsafeOutput
    case unexpectedModelActivity
}

struct DisabledClaudeUsageRunner: ClaudeUsageRunning {
    func getUsage() async throws -> Data { throw ClaudeUsageRunnerError.unavailable }
}

enum ClaudeWindow: String, CaseIterable {
    case fiveHour = "five_hour"
    case sevenDay = "seven_day"

    var label: String { self == .fiveHour ? "5시간 한도" : "7일 한도" }
}

struct ClaudeWindowValue: Equatable {
    let quota: QuotaMetric
    let source: ExternalUsageSource
    /// Local completion/receipt time, never presented as the server's own refresh time.
    let receivedAt: Date
}

struct ClaudeDirectResult {
    let windows: [ClaudeWindow: ClaudeWindowValue]
    let receivedAt: Date
    var extras = ClaudeAccountExtras()
}

/// Optional account details from the same SDK usage response. Every part is display-only, and each
/// "not reported" state is kept apart from "reported as none" so Tokenly never invents a value.
struct ClaudeAccountExtras: Equatable {
    /// Per-model weekly windows (Opus, Sonnet) when the plan has them; absent and null both mean none.
    var modelWindows: [QuotaMetric] = []
    /// nil = the response had no `extra_usage` key.
    var extraUsage: ClaudeExtraUsage?
    var limitResets: ClaudeLimitResets = .notReported
}

struct ClaudeExtraUsage: Equatable {
    /// nil = reported as null (no extra usage settings on this account).
    let isEnabled: Bool?
    /// Share of the monthly extra-usage limit used, 0–100; nil when not given.
    let usedPercent: Double?
}

/// "제한 초기화" in the Claude app. Read from undocumented `cedar_ember` / `juniper_tide` keys of the
/// usage response; Tokenly only displays them and never claims a reset.
enum ClaudeLimitResets: Equatable {
    /// Neither key was in the response (older CLI or a changed response).
    case notReported
    /// `grants` nil = `cedar_ember` came as null or was left out, so Claude sent no grant information;
    /// an empty list = it sent something, but no grant in it could be read.
    case reported(grants: [ClaudeResetGrant]?, sessionReset: ClaudeSessionReset?)

    static let empty = ClaudeLimitResets.reported(grants: [], sessionReset: nil)
    static let blank = ClaudeLimitResets.reported(grants: nil, sessionReset: nil)
}

struct ClaudeResetGrant: Equatable {
    let label: String?
    let resetsLeft: Int
    let resetsTotal: Int?
    let startsAt: Date?
    let endsAt: Date?
    let paused: Bool
}

struct ClaudeSessionReset: Equatable {
    let available: Bool
    let nextAvailableAt: Date?
    let resetsPerWeek: Int?
}

extension ClaudeLimitResets {
    /// Grants that still have resets left and have not ended, soonest end first (no end date last).
    func usableGrants(now: Date) -> [ClaudeResetGrant] {
        guard case .reported(let grants?, _) = self else { return [] }
        return grants.filter { $0.resetsLeft > 0 && ($0.endsAt.map { $0 > now } ?? true) }
            .sorted { ($0.endsAt ?? .distantFuture) < ($1.endsAt ?? .distantFuture) }
    }

    func usableCount(now: Date) -> Int { usableGrants(now: now).reduce(0) { $0 + $1.resetsLeft } }
}

struct ClaudeDirectUsageProvider {
    let runner: any ClaudeUsageRunning
    let now: () -> Date

    init(runner: any ClaudeUsageRunning = DisabledClaudeUsageRunner(), now: @escaping () -> Date = Date.init) {
        self.runner = runner
        self.now = now
    }

    func fetch() async throws -> ClaudeDirectResult {
        let data = try await runner.getUsage()
        return try ClaudeDirectUsageParser.parse(data, receivedAt: now())
    }
}

enum ClaudeDirectUsageParser {
    static func parse(_ data: Data, receivedAt: Date) throws -> ClaudeDirectResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExternalProviderError.invalidResponse
        }
        guard root["rate_limits_available"] as? Bool == true else {
            throw ExternalProviderError.noData
        }
        // `true` with a null/missing container is data unavailable, not a plan unsupported verdict.
        guard let limits = root["rate_limits"] as? [String: Any] else {
            throw ExternalProviderError.noData
        }
        var windows: [ClaudeWindow: ClaudeWindowValue] = [:]
        for window in ClaudeWindow.allCases {
            guard let raw = limits[window.rawValue] as? [String: Any],
                  let number = raw["utilization"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { continue }
            let utilization = number.doubleValue
            guard utilization.isFinite, (0...100).contains(utilization) else { continue }
            let reset = (raw["resets_at"] as? String).flatMap(parseReset)
            windows[window] = ClaudeWindowValue(
                quota: QuotaMetric(name: window.label, remainingPercent: 100 - utilization, resetsAt: reset),
                source: .directCLI, receivedAt: receivedAt)
        }
        guard !windows.isEmpty else { throw ExternalProviderError.noData }
        return ClaudeDirectResult(windows: windows, receivedAt: receivedAt, extras: parseExtras(limits))
    }

    static let modelWindows: [(key: String, label: String)] = [
        ("seven_day_opus", "7일 Opus 한도"), ("seven_day_sonnet", "7일 Sonnet 한도"),
    ]

    static func parseExtras(_ limits: [String: Any]) -> ClaudeAccountExtras {
        var extras = ClaudeAccountExtras()
        for (key, label) in modelWindows {
            guard let raw = limits[key] as? [String: Any], let used = percent(raw["utilization"]) else { continue }
            extras.modelWindows.append(QuotaMetric(name: label, remainingPercent: 100 - used,
                                                   resetsAt: (raw["resets_at"] as? String).flatMap(parseReset)))
        }
        if limits.keys.contains("extra_usage") {
            let raw = limits["extra_usage"] as? [String: Any]
            extras.extraUsage = ClaudeExtraUsage(isEnabled: boolean(raw?["is_enabled"]),
                                                 usedPercent: percent(raw?["utilization"]))
        }
        let hasGrants = limits.keys.contains("cedar_ember"), hasSession = limits.keys.contains("juniper_tide")
        if hasGrants || hasSession {
            let ember = limits["cedar_ember"]
            let sent = ember != nil && !(ember is NSNull)
            let grants = !sent ? nil : ((ember as? [String: Any])?["grants"] as? [[String: Any]] ?? [])
                .compactMap { raw -> ClaudeResetGrant? in
                    guard let left = integer(raw["resets_left"]) else { return nil }
                    return ClaudeResetGrant(label: (raw["label"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                            resetsLeft: left, resetsTotal: integer(raw["resets_total"]),
                                            startsAt: (raw["starts_at"] as? String).flatMap(parseReset),
                                            endsAt: (raw["ends_at"] as? String).flatMap(parseReset),
                                            paused: boolean(raw["paused"]) == true)
                }
            var session: ClaudeSessionReset?
            if let raw = limits["juniper_tide"] as? [String: Any], boolean(raw["eligible"]) == true {
                session = ClaudeSessionReset(available: boolean(raw["available"]) == true,
                                             nextAvailableAt: (raw["next_available_at"] as? String).flatMap(parseReset),
                                             resetsPerWeek: integer(raw["resets_per_week"]))
            }
            extras.limitResets = .reported(grants: grants, sessionReset: session)
        }
        return extras
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue.isFinite ? number.doubleValue : nil
    }

    private static func percent(_ value: Any?) -> Double? {
        number(value).flatMap { (0...100).contains($0) ? $0 : nil }
    }

    private static func integer(_ value: Any?) -> Int? {
        number(value).flatMap { $0 >= 0 && $0 <= 1000 && $0.rounded() == $0 ? Int($0) : nil }
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func parseReset(_ value: String) -> Date? {
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$"#,
                          options: .regularExpression) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

/// Testable connection policy. Not wired to ExternalProviderStore or any timer in this phase.
struct ClaudeUsageSelection {
    private(set) var directWindows: [ClaudeWindow: ClaudeWindowValue] = [:]
    private(set) var directExtras: ClaudeAccountExtras?
    private(set) var lastDirectSuccessAt: Date?
    private(set) var lastDirectError: ClaudeUsageRunnerError?

    mutating func accept(_ result: ClaudeDirectResult) {
        directWindows.merge(result.windows) { _, incoming in incoming }
        directExtras = result.extras
        lastDirectSuccessAt = result.receivedAt
        lastDirectError = nil
    }

    /// The latest direct extras while the direct data is still fresh; nil otherwise.
    func extras(now: Date, directMaxAge: TimeInterval) -> ClaudeAccountExtras? {
        guard let directExtras, let at = lastDirectSuccessAt, maxAgeContains(now.timeIntervalSince(at), directMaxAge)
        else { return nil }
        return directExtras
    }

    /// The CLI can answer from a stored snapshot taken just before a new 5-hour window started
    /// (2026-11-06): 0% used with no reset time. That empty window is not trusted over a fresh
    /// statusLine value that names an upcoming reset.
    static func isEmptyFiveHourWindow(_ value: ClaudeWindowValue) -> Bool {
        value.quota.remainingPercent >= 100 && value.quota.resetsAt == nil
    }

    private func maxAgeContains(_ age: TimeInterval, _ maxAge: TimeInterval) -> Bool {
        maxAge >= 0 && age >= 0 && age <= maxAge
    }

    mutating func fail(_ error: ClaudeUsageRunnerError) {
        lastDirectError = error
    }

    func displayed(statusLine: ExternalUsageSnapshot?, now: Date,
                   directMaxAge: TimeInterval, statusLineMaxAge: TimeInterval = 900)
        -> [ClaudeWindow: (value: ClaudeWindowValue, stale: Bool)] {
        var statusWindows: [ClaudeWindow: ClaudeWindowValue] = [:]
        if let statusLine, case .quotas(let quotas) = statusLine.metrics {
            for window in ClaudeWindow.allCases {
                if let quota = quotas.first(where: { $0.name == window.label }) {
                    statusWindows[window] = ClaudeWindowValue(quota: quota, source: .statusLine,
                                                             receivedAt: statusLine.fetchedAt)
                }
            }
        }
        func fresh(_ value: ClaudeWindowValue?, maxAge: TimeInterval) -> Bool {
            guard let value, maxAge >= 0 else { return false }
            let age = now.timeIntervalSince(value.receivedAt)
            return age >= 0 && age <= maxAge
        }
        var selected: [ClaudeWindow: (value: ClaudeWindowValue, stale: Bool)] = [:]
        for window in ClaudeWindow.allCases {
            let direct = directWindows[window], status = statusWindows[window]
            if window == .fiveHour, let direct, fresh(direct, maxAge: directMaxAge),
               Self.isEmptyFiveHourWindow(direct), let status, fresh(status, maxAge: statusLineMaxAge),
               let reset = status.quota.resetsAt, reset > now {
                selected[window] = (status, false)
            } else if fresh(direct, maxAge: directMaxAge), let direct {
                selected[window] = (direct, false)
            } else if fresh(status, maxAge: statusLineMaxAge), let status {
                selected[window] = (status, false)
            } else if let last = [direct, status].compactMap({ $0 }).max(by: { $0.receivedAt < $1.receivedAt }) {
                selected[window] = (last, true)
            }
        }
        return selected
    }
}
