import AppKit
import Combine
import Foundation

/// A plain dotted release version such as "0.5.1" or "v0.6.0". Suffixes ("-beta") are not accepted.
struct AppVersion: Comparable, CustomStringConvertible {
    let parts: [Int]

    init?(_ text: String) {
        var body = Substring(text.trimmingCharacters(in: .whitespaces))
        if body.first == "v" || body.first == "V" { body = body.dropFirst() }
        let pieces = body.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(pieces.count) else { return nil }
        var numbers: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.allSatisfy(\.isASCII), piece.allSatisfy(\.isNumber),
                  let number = Int(piece) else { return nil }
            numbers.append(number)
        }
        parts = numbers
    }

    var description: String { parts.map(String.init).joined(separator: ".") }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        for index in 0..<max(lhs.parts.count, rhs.parts.count) {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool { !(lhs < rhs) && !(rhs < lhs) }
}

/// The newest published GitHub Release, as far as Tokenly needs it.
struct LatestRelease: Equatable {
    let tag: String
    let url: URL
    var version: AppVersion? { AppVersion(tag) }

    static let fallbackURL = URL(string: "https://github.com/jbbdyee/Tokenly/releases/latest")!

    /// Reads GitHub's `releases/latest` answer. Drafts, pre-releases and unreadable tags give nil.
    static func parse(_ data: Data) -> LatestRelease? {
        struct Payload: Decodable {
            let tag_name: String
            let html_url: String?
            let draft: Bool?
            let prerelease: Bool?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.draft != true, payload.prerelease != true,
              AppVersion(payload.tag_name) != nil else { return nil }
        // Only ever open a github.com page from this answer.
        var url = fallbackURL
        if let text = payload.html_url, let candidate = URL(string: text),
           candidate.scheme == "https", candidate.host == "github.com" {
            url = candidate
        }
        return LatestRelease(tag: payload.tag_name, url: url)
    }
}

enum UpdateCheckOutcome: Equatable {
    case upToDate
    case available
    case failed
}

/// Asks GitHub for the latest Tokenly release at most once a day and remembers what it found.
/// A failed or unreadable answer shows nothing; it is only recorded so the next day tries again.
@MainActor
final class UpdateChecker: ObservableObject {
    static let enabledKey = "update.checkEnabled"
    static let lastCheckKey = "update.lastCheckAt"
    static let lastOutcomeKey = "update.lastOutcome"
    static let latestTagKey = "update.latestTag"
    static let latestURLKey = "update.latestURL"
    static let checkInterval: TimeInterval = 24 * 60 * 60
    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/jbbdyee/Tokenly/releases/latest")!

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                available = storedRelease().flatMap(shownRelease)
                checkIfDue()
            } else {
                available = nil
            }
        }
    }
    /// Set only while checking is on and the latest release is newer than this app.
    @Published private(set) var available: LatestRelease? = nil
    @Published private(set) var lastCheckAt: Date? = nil
    @Published private(set) var lastOutcome: UpdateCheckOutcome? = nil

    let currentVersion: AppVersion?
    private let defaults: UserDefaults
    private let now: () -> Date
    private let fetch: () async throws -> Data
    private var timer: Timer?
    private var isChecking = false
    private let wakeNotifications: NotificationCenter
    private var powerSubscriptions: [AnyCancellable] = []
    private var wakeCheckTimer: Timer?
    private var lastWakeAt: Date?
    /// Set between willSleep and didWake. Hourly ticks during a dark wake see it and do nothing.
    private(set) var isSystemAsleep = false
    /// After a full wake the network may still be coming up; the wake check waits this long.
    let wakeDelay: TimeInterval

    init(currentVersion: String?,
         defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         wakeNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         wakeDelay: TimeInterval = 20,
         fetch: @escaping () async throws -> Data) {
        self.currentVersion = currentVersion.flatMap(AppVersion.init)
        self.defaults = defaults
        self.now = now
        self.wakeNotifications = wakeNotifications
        self.wakeDelay = max(0, wakeDelay)
        self.fetch = fetch
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        lastCheckAt = defaults.object(forKey: Self.lastCheckKey) as? Date
        lastOutcome = defaults.string(forKey: Self.lastOutcomeKey).flatMap(Self.outcome(named:))
        available = storedRelease().flatMap(shownRelease)
    }

    private func storedRelease() -> LatestRelease? {
        guard let tag = defaults.string(forKey: Self.latestTagKey),
              let text = defaults.string(forKey: Self.latestURLKey), let url = URL(string: text) else { return nil }
        return LatestRelease(tag: tag, url: url)
    }

    /// Checks now if a day has passed, then looks again every hour (cheap: no request until due).
    func start() {
        checkIfDue()
        guard timer == nil else { return }
        powerSubscriptions = [
            wakeNotifications.publisher(for: NSWorkspace.willSleepNotification).sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemWillSleep() }
            },
            wakeNotifications.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemDidWake() }
            }
        ]
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkOnTimer() }
        }
    }

    func handleSystemWillSleep() {
        isSystemAsleep = true
        wakeCheckTimer?.invalidate()
        wakeCheckTimer = nil
    }

    /// One delayed check per wake (only if a day has passed); repeated wake notifications replace the pending timer.
    func handleSystemDidWake() {
        isSystemAsleep = false
        lastWakeAt = now()
        wakeCheckTimer?.invalidate()
        wakeCheckTimer = Timer.scheduledTimer(withTimeInterval: wakeDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wakeCheckTimer = nil
                guard !self.isSystemAsleep else { return }
                self.checkIfDue()
            }
        }
    }

    /// The hourly tick. An overdue tick in a dark wake would likely fail without network and then wait a
    /// whole day, so it skips while asleep and just after a wake; the wake check covers it.
    @discardableResult
    func checkOnTimer() -> Task<Void, Never>? {
        guard !isSystemAsleep else { return nil }
        if let lastWakeAt {
            let elapsed = now().timeIntervalSince(lastWakeAt)
            if elapsed >= 0 && elapsed < wakeDelay { return nil }
        }
        return checkIfDue()
    }

    var isDue: Bool {
        guard let last = lastCheckAt else { return true }
        let elapsed = now().timeIntervalSince(last)
        return elapsed < 0 || elapsed >= Self.checkInterval // A clock set back must not block checks forever.
    }

    @discardableResult
    func checkIfDue() -> Task<Void, Never>? {
        guard isEnabled, currentVersion != nil, !isChecking, isDue else { return nil }
        isChecking = true
        return Task {
            defer { isChecking = false }
            let release: LatestRelease?
            do { release = LatestRelease.parse(try await fetch()) } catch { release = nil }
            record(release)
        }
    }

    private func record(_ release: LatestRelease?) {
        lastCheckAt = now()
        defaults.set(lastCheckAt, forKey: Self.lastCheckKey)
        guard let release else {
            lastOutcome = .failed
            defaults.set("failed", forKey: Self.lastOutcomeKey)
            return // Keep whatever was found before; never guess a version.
        }
        defaults.set(release.tag, forKey: Self.latestTagKey)
        defaults.set(release.url.absoluteString, forKey: Self.latestURLKey)
        available = shownRelease(release)
        lastOutcome = available == nil ? .upToDate : .available
        defaults.set(lastOutcome == .available ? "available" : "upToDate", forKey: Self.lastOutcomeKey)
    }

    private func shownRelease(_ release: LatestRelease) -> LatestRelease? {
        guard isEnabled, let current = currentVersion, let latest = release.version, latest > current else {
            return nil
        }
        return release
    }

    private static func outcome(named name: String) -> UpdateCheckOutcome? {
        switch name {
        case "upToDate": .upToDate
        case "available": .available
        case "failed": .failed
        default: nil
        }
    }

    /// One anonymous request to GitHub's public API. Only the app name and version are sent.
    static func gitHubFetch(appVersion: String) -> () async throws -> Data {
        {
            var request = URLRequest(url: latestReleaseAPI, timeoutInterval: 15)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Tokenly/\(appVersion)", forHTTPHeaderField: "User-Agent")
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return data
        }
    }
}

enum UpdateCheckCopy {
    static func available(tag: String) -> String { "새 버전 \(tag) 출시 · 받으러 가기" }

    static func settingsStatus(isEnabled: Bool, lastCheckAt: Date?, outcome: UpdateCheckOutcome?,
                               available: LatestRelease?, now: Date = Date()) -> String {
        guard isEnabled else { return "꺼짐 · GitHub에 묻지 않고 알림도 띄우지 않습니다." }
        let intro = "하루 1회 GitHub에서 최신 공개 버전을 확인해 팝오버에 알려 줍니다."
        guard let lastCheckAt else { return "\(intro) 아직 확인하지 않았습니다." }
        let result: String
        if let available {
            result = "새 버전 \(available.tag) 있음"
        } else {
            switch outcome {
            case .failed: result = "확인 실패(다음 날 다시 확인)"
            case .upToDate, .available: result = "최신 버전 사용 중"
            case nil: result = "결과 없음"
            }
        }
        return "\(intro)\n마지막 확인 \(CompactDateTime.string(for: lastCheckAt, now: now)) · \(result)"
    }
}
