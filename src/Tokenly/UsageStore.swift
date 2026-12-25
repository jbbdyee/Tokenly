import AppKit
import Combine
import SwiftUI

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    /// The last failure was Codex saying its sign-in expired.
    @Published private(set) var needsLogin = false

    /// Title beside "Codex" in the popover; nil when there is nothing to flag.
    var statusText: String? {
        if errorMessage != nil {
            let title = needsLogin ? "로그인 필요" : nil
            guard snapshot != nil else { return title ?? "연결 오류" }
            return "\(title ?? "조회 실패") · 이전 데이터"
        }
        if isRefreshing { return "갱신 중" }
        if snapshot?.windows.contains(where: { $0.remainingPercent <= 0 }) == true { return "일부 한도 소진" }
        return nil
    }

    var menuBarText: String {
        guard let summary = snapshot?.menuBarSummary else {
            if isRefreshing { return "조회 중" }
            return errorMessage == nil ? "데이터 없음" : "조회 실패"
        }
        return errorMessage == nil ? summary : "이전 · \(summary)"
    }

    private let provider: any UsageProvider
    private let now: @MainActor () -> Date
    private let wakeNotifications: NotificationCenter
    private var refreshTimer: Timer?
    private var powerSubscriptions: [AnyCancellable] = []
    private var wakeRefreshTimer: Timer?
    private var lastAttemptAt: Date?
    private var lastWakeAt: Date?
    /// Set between willSleep and didWake. Timer ticks during a dark wake see it and do nothing.
    private(set) var isSystemAsleep = false
    /// After a full wake the network may still be coming up; the wake refresh waits this long.
    let wakeDelay: TimeInterval
    static let attentionRefreshInterval: TimeInterval = 60
    static let automaticRefreshInterval: TimeInterval = 60
    static let failedAutomaticRetryInterval: TimeInterval = 300

    init(provider: any UsageProvider, now: @escaping @MainActor () -> Date = Date.init,
         wakeNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         wakeDelay: TimeInterval = 20) {
        self.provider = provider
        self.now = now
        self.wakeNotifications = wakeNotifications
        self.wakeDelay = max(0, wakeDelay)
    }

    func start() {
        guard refreshTimer == nil else { return }
        refresh()
        powerSubscriptions = [
            wakeNotifications.publisher(for: NSWorkspace.willSleepNotification).sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemWillSleep() }
            },
            wakeNotifications.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemDidWake() }
            }
        ]
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Self.automaticRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshOnTimer() }
        }
    }

    /// Popover opens, wakes and timer ticks may cluster. Conditional refresh needs both
    /// old successful data and at least a minute since any attempt; manual refresh bypasses this gate.
    @discardableResult
    func refreshIfStale() -> Task<Void, Never>? {
        guard !isRefreshing else { return nil }
        let current = now()
        if let lastSuccess = snapshot?.fetchedAt {
            let age = current.timeIntervalSince(lastSuccess)
            if age >= 0 && age < Self.attentionRefreshInterval { return nil }
        }
        if let lastAttemptAt {
            let elapsed = current.timeIntervalSince(lastAttemptAt)
            if elapsed >= 0 && elapsed < Self.attentionRefreshInterval { return nil }
        }
        return refresh()
    }

    func handleSystemWillSleep() {
        isSystemAsleep = true
        wakeRefreshTimer?.invalidate()
        wakeRefreshTimer = nil
    }

    /// One delayed refresh per wake; repeated wake notifications replace the pending timer.
    func handleSystemDidWake() {
        isSystemAsleep = false
        lastWakeAt = now()
        wakeRefreshTimer?.invalidate()
        wakeRefreshTimer = Timer.scheduledTimer(withTimeInterval: wakeDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wakeRefreshTimer = nil
                guard !self.isSystemAsleep else { return }
                _ = self.refreshIfStale()
            }
        }
    }

    @discardableResult
    func refreshOnTimer() -> Task<Void, Never>? {
        // A dark wake can run the overdue tick before the network is up; the wake refresh covers it.
        guard !isSystemAsleep else { return nil }
        if let lastWakeAt {
            let elapsed = now().timeIntervalSince(lastWakeAt)
            if elapsed >= 0 && elapsed < wakeDelay { return nil }
        }
        if errorMessage != nil, let lastAttemptAt {
            let elapsed = now().timeIntervalSince(lastAttemptAt)
            if elapsed >= 0 && elapsed < Self.failedAutomaticRetryInterval { return nil }
        }
        return refreshIfStale()
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard !isRefreshing else { return nil }
        isRefreshing = true
        lastAttemptAt = now()
        return Task {
            defer { isRefreshing = false }
            do {
                snapshot = try await provider.fetch()
                errorMessage = nil
                needsLogin = false
            } catch {
                if case .requestFailed(let failure)? = error as? UsageProviderError {
                    needsLogin = failure.needsLogin
                } else {
                    needsLogin = false
                }
                errorMessage = (error as? UsageProviderError)?.userMessage
                    ?? "Codex 사용량을 조회하지 못했습니다. 다시 시도해 주세요."
            }
        }
    }
}
