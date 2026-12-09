import Foundation
import AppKit

enum ExternalLoadState {
    case idle
    case loading
    case success(ExternalUsageSnapshot)
    case failure(ExternalProviderError, previous: ExternalUsageSnapshot?)

    var snapshot: ExternalUsageSnapshot? {
        switch self {
        case .success(let value): value
        case .failure(_, let previous): previous
        default: nil
        }
    }
    var isLoading: Bool { if case .loading = self { true } else { false } }
}

@MainActor
final class ExternalProviderStore: ObservableObject {
    @Published private(set) var states: [ExternalProviderID: ExternalLoadState] = [:]
    /// Latest finished result per provider; unlike `states` it never shows `.loading`.
    @Published private(set) var settledStates: [ExternalProviderID: ExternalLoadState] = [:]
    /// Most recent valid quotas seen this session or kept in the provider's local feed file.
    @Published private(set) var lastValidQuotas: [ExternalProviderID: [QuotaMetric]] = [:]
    @Published private(set) var agySourceTimes: [ExternalUsageSource: Date] = [:]
    private let providers: [ExternalProviderID: any ExternalUsageProvider]
    private let displaySettings: ProviderDisplaySettings
    private let now: () -> Date
    let automaticTickInterval: TimeInterval
    private var timer: Timer?
    private var lastAutomaticAGYAttempt: Date?
    private var claudeWakeObserver: NSObjectProtocol?
#if TOKENLY_CLAUDE_DEV
    private var realOnceStarted = false
    private var realTwoStarted = false
    private var scheduledClaudeFollowUps = 0
    private var mockStarted = false
#endif
#if !TOKENLY_CLAUDE_DEV
    /// Direct SDK route health (stopped, waiting to retry, rate limited); nil without the SDK route.
    @Published private(set) var claudeDirectStatus: ClaudeDirectRefreshStatus?
    /// Result of the last manual refresh request for the direct route.
    @Published private(set) var claudeManualRetry: ClaudeManualRetryDecision?
    /// When a manual refresh started a direct request that did not succeed; cleared by the next success.
    @Published private(set) var claudeManualFailureAt: Date?
    private var claudeTimer: Timer?
    private var claudeSleepObserver: NSObjectProtocol?
    /// Display sleep/wake and screen lock/unlock observers; installed once with the sleep observer.
    private var claudeScreenObservers: [NSObjectProtocol] = []
    private var claudeLockObservers: [DistributedNotificationObserver] = []
    /// Set between willSleep and didWake. Timers that fire during a dark wake see it and do nothing.
    private(set) var isSystemAsleep = false
    /// Set between the screen lock and unlock notifications.
    private(set) var isScreenLocked = false
    /// Set while every display is asleep, even if the Mac itself stays awake.
    private(set) var isDisplayAsleep = false
    /// Last full wake; an unlock soon after it still waits `claudeWakeDelay` for the network.
    private var lastSystemWakeAt: Date?
    /// No automatic Claude request is scheduled or started while nobody can see the result.
    var isClaudePaused: Bool { isSystemAsleep || isScreenLocked || isDisplayAsleep }
    /// After a full wake the network may still be coming up; the first Claude refresh waits this long.
    let claudeWakeDelay: TimeInterval
    private var directClaudeEnabled: Bool {
        (providers[.claude] as? ClaudeOptionalUsageProvider)?.usesDirectSDK == true
    }
#endif

    init(displaySettings: ProviderDisplaySettings,
         now: @escaping () -> Date = Date.init,
         automaticTickInterval: TimeInterval = 300,
         claudeWakeDelay: TimeInterval = 20,
         providers: [ExternalProviderID: any ExternalUsageProvider] = [
             .claude: ClaudeSubscriptionProvider(),
             .antigravity: AGYCombinedProvider(),
             .openAIAPI: OpenAIAPIUsageProvider()
         ]) {
        self.displaySettings = displaySettings
        self.now = now
        self.automaticTickInterval = automaticTickInterval == 60 ? 60 : 300
        self.providers = providers
#if !TOKENLY_CLAUDE_DEV
        self.claudeWakeDelay = max(0, claudeWakeDelay)
#endif
    }

    func start() {
#if TOKENLY_CLAUDE_DEV
        if ClaudeDevelopmentConfiguration.isMockSixty {
            guard !realTwoStarted else { return }
            realTwoStarted = true
            _ = refresh(.claude)
            return // One completion may schedule one further attempt; never a repeating timer.
        }
        if ClaudeDevelopmentConfiguration.isMock {
            guard !mockStarted else { return }
            mockStarted = true
            refreshSelected()
            return // UI fixture never installs an automatic timer or wake observer.
        }
        if ClaudeDevelopmentConfiguration.isRealOnce {
            guard !realOnceStarted else { return }
            realOnceStarted = true
            refreshSelected()
            return // No repeating timer or wake observer for the one-shot account check.
        }
        if ClaudeDevelopmentConfiguration.isRealTwo || ClaudeDevelopmentConfiguration.isRealSixty ||
            ClaudeDevelopmentConfiguration.isRealThree {
            guard !realTwoStarted else { return }
            realTwoStarted = true
            _ = refresh(.claude)
            return // Completion may schedule one nonrepeating timer; no wake observer.
        }
#endif
        guard timer == nil else { return }
        refreshSelected()
#if !TOKENLY_CLAUDE_DEV
        if directClaudeEnabled, displaySettings.showsClaude { _ = refresh(.claude) }
#endif
#if TOKENLY_CLAUDE_DEV
        let observeClaudeWake = ClaudeDevelopmentConfiguration.isEnabled
#else
        let observeClaudeWake = directClaudeEnabled
#endif
        if claudeWakeObserver == nil, observeClaudeWake {
            claudeWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
#if !TOKENLY_CLAUDE_DEV
                    self?.handleSystemDidWake()
#else
                    guard let self, self.displaySettings.showsClaude else { return }
                    _ = self.refresh(.claude) // The provider gate checks eligibility after wake.
#endif
                }
            }
        }
#if !TOKENLY_CLAUDE_DEV
        if claudeSleepObserver == nil, directClaudeEnabled {
            claudeSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemWillSleep() }
            }
            let workspace = NSWorkspace.shared.notificationCenter
            let displayEvents: [(Notification.Name, Bool)] = [
                (NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)
            ]
            claudeScreenObservers = displayEvents.map { name, asleep in
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.handleDisplayAsleep(asleep) }
                }
            }
            // Not documented by Apple, but posted by the system on screen lock and unlock.
            // A missing notification only means Tokenly keeps refreshing as before.
            claudeLockObservers = [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)]
                .map { name, locked in
                    DistributedNotificationObserver(name: name) { [weak self] in
                        Task { @MainActor [weak self] in self?.handleScreenLocked(locked) }
                    }
                }
        }
#endif
#if !TOKENLY_CLAUDE_DEV
        let tickInterval: TimeInterval = 300
#else
        let tickInterval = automaticTickInterval
#endif
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshSelected() }
        }
    }

    func refreshSelected(force: Bool = false) {
        if displaySettings.showsAGY,
           force || lastAutomaticAGYAttempt.map({ now().timeIntervalSince($0) >= 300 }) != false {
            if refresh(.antigravity) != nil, !force { lastAutomaticAGYAttempt = now() }
        }
#if !TOKENLY_CLAUDE_DEV
        if displaySettings.showsClaude, force, directClaudeEnabled,
           let claude = providers[.claude] as? ClaudeOptionalUsageProvider {
            Task {
                let decision = await claude.prepareManualRetry()
                claudeManualRetry = decision
                let started = now()
                guard let task = refresh(.claude) else { return }
                await task.value
                // Only a request this refresh was allowed to start can fail; a refusal is shown separately.
                if decision == .allowed, (claudeDirectStatus?.lastSuccessAt ?? .distantPast) < started {
                    claudeManualFailureAt = now()
                }
            }
        } else if displaySettings.showsClaude, force || !directClaudeEnabled {
            _ = refresh(.claude)
        }
#else
        if displaySettings.showsClaude { _ = refresh(.claude) }
#endif
        // OpenAI API account integration is paused; retain the provider implementation.
    }

    @discardableResult
    func refresh(_ id: ExternalProviderID) -> Task<Void, Never>? {
        guard id != .openAIAPI else { return nil }
        guard let provider = providers[id], states[id]?.isLoading != true else { return nil }
        let previous = states[id]?.snapshot
        states[id] = .loading
        return Task {
            let result: ExternalLoadState
            do { result = .success(try await provider.fetch()) }
            catch { result = .failure((error as? ExternalProviderError) ?? .connection, previous: previous) }
            var settled = result
            if id == .antigravity, case .success(let incoming) = result,
               let old = previous, incoming.fetchedAt < old.fetchedAt {
                settled = .failure(.staleData, previous: old)
            }
            states[id] = settled
            settledStates[id] = settled
#if !TOKENLY_CLAUDE_DEV
            if id == .claude, let claude = provider as? ClaudeOptionalUsageProvider, claude.usesDirectSDK {
                claudeDirectStatus = await claude.directStatus()
                if let failed = claudeManualFailureAt, let success = claudeDirectStatus?.lastSuccessAt,
                   success > failed {
                    claudeManualFailureAt = nil
                }
                if !isClaudePaused { scheduleClaude(at: await claude.nextAutomaticRefresh()) }
            }
#endif
#if TOKENLY_CLAUDE_DEV
            if id == .claude, case .success(let snapshot) = settled {
                ClaudeDevelopmentConfiguration.recordStore(snapshot)
            }
            if id == .claude,
               ClaudeDevelopmentConfiguration.isRealTwo || ClaudeDevelopmentConfiguration.isRealSixty ||
                   ClaudeDevelopmentConfiguration.isRealThree ||
                   ClaudeDevelopmentConfiguration.isMockSixty,
               scheduledClaudeFollowUps < (ClaudeDevelopmentConfiguration.isRealThree ? 2 : 1),
               Self.shouldScheduleSecondClaudeAttempt(settled) {
                scheduledClaudeFollowUps += 1
                let interval: TimeInterval = ClaudeDevelopmentConfiguration.isRealSixty ||
                    ClaudeDevelopmentConfiguration.isMockSixty ||
                    ClaudeDevelopmentConfiguration.isRealThree ? 60 : 300
                timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.timer = nil
                        _ = self.refresh(.claude)
                    }
                }
            }
#endif
            if case .success(let snapshot) = result, id == .antigravity {
                for (source, date) in snapshot.sourceTimes {
                    if date > (agySourceTimes[source] ?? .distantPast) { agySourceTimes[source] = date }
                }
            }
            if case .success(let snapshot) = settled, case .quotas(let quotas) = snapshot.metrics, !quotas.isEmpty {
                lastValidQuotas[id] = quotas
            } else if lastValidQuotas[id] == nil, let stored = provider.storedQuotaRecord(), !stored.isEmpty {
                lastValidQuotas[id] = stored
            }
        }
    }

    func state(for id: ExternalProviderID) -> ExternalLoadState { states[id] ?? .idle }
    func settledState(for id: ExternalProviderID) -> ExternalLoadState { settledStates[id] ?? .idle }

#if !TOKENLY_CLAUDE_DEV
    private func scheduleClaude(at date: Date?) {
        claudeTimer?.invalidate()
        claudeTimer = nil
        guard let date, displaySettings.showsClaude else { return }
        claudeTimer = Timer.scheduledTimer(withTimeInterval: max(0.1, date.timeIntervalSince(now())),
                                          repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.claudeTimer = nil
                // A dark wake can run overdue timers before the network is up; wait for didWake instead.
                guard !self.isClaudePaused, self.displaySettings.showsClaude else { return }
                _ = self.refresh(.claude)
            }
        }
    }

    func handleSystemWillSleep() {
        isSystemAsleep = true
        pauseClaude()
    }

    /// One delayed refresh per wake; repeated wake notifications replace the pending timer.
    func handleSystemDidWake() {
        isSystemAsleep = false
        lastSystemWakeAt = now()
        resumeClaude()
    }

    func handleScreenLocked(_ locked: Bool) {
        isScreenLocked = locked
        if locked { pauseClaude() } else { resumeClaude() }
    }

    func handleDisplayAsleep(_ asleep: Bool) {
        isDisplayAsleep = asleep
        if asleep { pauseClaude() } else { resumeClaude() }
    }

    /// A request already running finishes; only the next automatic one is cancelled.
    private func pauseClaude() {
        claudeTimer?.invalidate()
        claudeTimer = nil
    }

    /// Refreshes as soon as every pause has ended. The gate still enforces the 60 s spacing:
    /// a refused attempt only reads the statusLine feed and schedules the next eligible time.
    private func resumeClaude() {
        guard !isClaudePaused, directClaudeEnabled else { return }
        let networkReady = lastSystemWakeAt?.addingTimeInterval(claudeWakeDelay) ?? .distantPast
        scheduleClaude(at: max(now(), networkReady))
    }
#endif

#if TOKENLY_CLAUDE_DEV
    static func shouldScheduleSecondClaudeAttempt(_ state: ExternalLoadState) -> Bool {
        guard case .success(let snapshot) = state else { return false }
        return snapshot.sourceTimes[.directCLI] != nil
    }
#endif
}

#if !TOKENLY_CLAUDE_DEV
/// Distributed notifications are held back while an app is inactive, which a menu bar app nearly
/// always is; the selector API is the only one that can ask for immediate delivery.
private final class DistributedNotificationObserver: NSObject {
    private let handler: () -> Void

    init(name: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(receive(_:)), name: Notification.Name(name), object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    @objc private func receive(_ notification: Notification) { handler() }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }
}
#endif
