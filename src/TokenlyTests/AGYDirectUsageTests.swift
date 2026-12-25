import Foundation
import XCTest
@testable import Tokenly

final class AGYDirectUsageTests: XCTestCase {
    private let fetchedAt = Date(timeIntervalSince1970: 1_793_400_000)

    private func response(_ buckets: String, status: String = "SUCCESS") -> Data {
        Data("""
        {"status":"\(status)","num_turns":0,
         "usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},
         "command":{"name":"usage","data":{"note":"ignored","models":[
           {"name":"subscription","description":"test","buckets":[\(buckets)]}
         ]}}}
        """.utf8)
    }

    private var weekly: String {
        #"{"id":"gemini-weekly","name":"Weekly","description":"test","window":"7d","remaining_fraction":0.37,"reset_time":"2026-11-01T01:00:00Z"}"#
    }

    func testWeeklyBucketConvertsToStatusLineDisplayModelWithoutInventingFiveHour() throws {
        let snapshot = try AGYDirectUsageParser.parse(response(weekly), fetchedAt: fetchedAt)
        XCTAssertEqual(snapshot.source, .directCLI)
        XCTAssertEqual(snapshot.sourceTimes[.directCLI], fetchedAt)
        guard case .quotas(let quotas) = snapshot.metrics else { return XCTFail("expected quota") }
        XCTAssertEqual(quotas.map(\.name), ["gemini-weekly"])
        XCTAssertEqual(quotas[0].remainingPercent, 37, accuracy: 0.001)
        XCTAssertNotNil(quotas[0].resetsAt)
        XCTAssertEqual(AGYQuotaSummary.text(for: quotas), "37% 남음")
    }

    func testBothKnownWeeklyBucketsSelectedAndOtherWindowsIgnored() throws {
        let second = #"{"id":"3p-weekly","name":"Other weekly","window":"7d","remaining_fraction":0.8,"reset_time":"2026-11-02T00:00:00.123Z"}"#
        let hourly = #"{"id":"five-hour","name":"5h","window":"5h","remaining_fraction":0.1,"reset_time":"2026-11-01T00:00:00Z"}"#
        let snapshot = try AGYDirectUsageParser.parse(response([weekly, second, hourly].joined(separator: ",")), fetchedAt: fetchedAt)
        guard case .quotas(let quotas) = snapshot.metrics else { return XCTFail("expected quotas") }
        XCTAssertEqual(quotas.map(\.name), ["3p-weekly", "gemini-weekly"])
        XCTAssertEqual(quotas.map(\.remainingPercent), [80, 37])
        XCTAssertNotNil(quotas[0].resetsAt)
    }

    func testInvalidFractionResetAndMissingRequiredFieldsFail() {
        for bad in [
            weekly.replacingOccurrences(of: "0.37", with: "1.4"),
            weekly.replacingOccurrences(of: "0.37", with: "-0.1"),
            weekly.replacingOccurrences(of: "2026-11-01T01:00:00Z", with: "tomorrow"),
            weekly.replacingOccurrences(of: "\"reset_time\":\"2026-11-01T01:00:00Z\"", with: ""),
            weekly.replacingOccurrences(of: "\"remaining_fraction\":0.37,", with: "")
        ] {
            XCTAssertThrowsError(try AGYDirectUsageParser.parse(response(bad), fetchedAt: fetchedAt))
        }
        XCTAssertThrowsError(try AGYDirectUsageParser.parse(Data("invalid".utf8), fetchedAt: fetchedAt))
        XCTAssertThrowsError(try AGYDirectUsageParser.parse(response(weekly, status: "ERROR"), fetchedAt: fetchedAt))
        let consumed = String(decoding: response(weekly), as: UTF8.self)
            .replacingOccurrences(of: "\"num_turns\":0", with: "\"num_turns\":1")
        XCTAssertThrowsError(try AGYDirectUsageParser.parse(Data(consumed.utf8), fetchedAt: fetchedAt))
    }

    func testUnknownBucketDoesNotBecomeFiveHourOrWeekly() {
        let hourly = #"{"id":"five-hour","name":"5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-11-01T00:00:00Z"}"#
        XCTAssertThrowsError(try AGYDirectUsageParser.parse(response(hourly), fetchedAt: fetchedAt)) {
            XCTAssertEqual($0 as? ExternalProviderError, .noData)
        }
    }

    func testDirectFailureFallsBackToStatusLineAndRetainsSources() async throws {
        let feed = ExternalUsageSnapshot(metrics: .quotas([QuotaMetric(name: "gemini-weekly", remainingPercent: 42, resetsAt: nil)]),
                                         fetchedAt: fetchedAt.addingTimeInterval(-30))
        let combined = AGYCombinedProvider(direct: StubAGYProvider(result: .failure(.timeout)),
                                           statusLine: StubAGYProvider(result: .success(feed)))
        let result = try await combined.fetch()
        XCTAssertEqual(result.source, .statusLine)
        XCTAssertEqual(result.sourceTimes[.statusLine], feed.fetchedAt)
        XCTAssertEqual(result.metrics, feed.metrics)
    }

    @MainActor
    func testOlderStatusLineFallbackDoesNotOverwriteDirectSuccess() async throws {
        let suite = TestDefaults.suite("AGYDirectOlderFallback")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        let direct = ExternalUsageSnapshot(metrics: .quotas([QuotaMetric(name: "gemini-weekly", remainingPercent: 73, resetsAt: nil)]),
                                           fetchedAt: fetchedAt, source: .directCLI, sourceTimes: [.directCLI: fetchedAt])
        let feed = ExternalUsageSnapshot(metrics: .quotas([QuotaMetric(name: "gemini-weekly", remainingPercent: 49, resetsAt: nil)]),
                                         fetchedAt: fetchedAt.addingTimeInterval(-60), source: .statusLine,
                                         sourceTimes: [.statusLine: fetchedAt.addingTimeInterval(-60)])
        let provider = SequenceAGYProvider(results: [.success(direct), .success(feed)])
        let store = ExternalProviderStore(displaySettings: settings, providers: [.antigravity: provider])
        await store.refresh(.antigravity)?.value
        await store.refresh(.antigravity)?.value
        guard case .failure(.staleData, let previous) = store.state(for: .antigravity),
              case .quotas(let quotas) = previous?.metrics else { return XCTFail("expected last direct result") }
        XCTAssertEqual(quotas[0].remainingPercent, 73)
        XCTAssertEqual(store.agySourceTimes[.directCLI], fetchedAt)
        XCTAssertEqual(store.agySourceTimes[.statusLine], feed.fetchedAt)
    }

    @MainActor
    func testStorePreventsDuplicateAndRetainsLastSuccessOnFailure() async throws {
        let suite = TestDefaults.suite("AGYDirectDuplicate")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        let provider = ControlledAGYProvider()
        let store = ExternalProviderStore(displaySettings: settings, providers: [.antigravity: provider])
        let first = try XCTUnwrap(store.refresh(.antigravity))
        XCTAssertNil(store.refresh(.antigravity))
        await provider.complete(.success(ExternalUsageSnapshot(
            metrics: .quotas([QuotaMetric(name: "gemini-weekly", remainingPercent: 61, resetsAt: nil)]),
            fetchedAt: fetchedAt, source: .directCLI, sourceTimes: [.directCLI: fetchedAt])))
        await first.value
        XCTAssertEqual(store.agySourceTimes[.directCLI], fetchedAt)
        let second = try XCTUnwrap(store.refresh(.antigravity))
        await provider.complete(.failure(.timeout))
        await second.value
        guard case .failure(.timeout, let previous) = store.state(for: .antigravity),
              case .quotas(let quotas) = previous?.metrics else { return XCTFail("expected prior success") }
        XCTAssertEqual(quotas[0].remainingPercent, 61)
        XCTAssertEqual(previous?.fetchedAt, fetchedAt)
        let count = await provider.count
        XCTAssertEqual(count, 2)
    }

    func testCLIUnavailableIsClassifiedWithoutRunningCLI() async {
        let runner = AGYCLICommandRunner(executableURL: URL(fileURLWithPath: "/nonexistent/agy"))
        do { _ = try await runner.run(); XCTFail("expected unavailable") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .cliUnavailable) }
    }

    func testFakeCLIAuthenticationFailureAndTimeoutAreClassified() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("agy-test")
        try "#!/bin/sh\necho 'authentication required' >&2\nexit 1\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        do { _ = try await AGYCLICommandRunner(executableURL: executable).run(); XCTFail("expected auth error") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .cliAuthenticationRequired) }
        try "#!/bin/sh\necho 'service unavailable' >&2\nexit 3\n".write(to: executable, atomically: true, encoding: .utf8)
        do { _ = try await AGYCLICommandRunner(executableURL: executable).run(); XCTFail("expected connection error") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .connection) }
        try "#!/bin/sh\nexec sleep 2\n".write(to: executable, atomically: true, encoding: .utf8)
        do { _ = try await AGYCLICommandRunner(executableURL: executable, timeout: 0.1).run(); XCTFail("expected timeout") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .timeout) }
    }

    @MainActor
    func testAutomaticAGYAttemptsWaitFiveMinutesEvenAfterFailure() async throws {
        let suite = TestDefaults.suite("AGYDirectTimer")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        settings.showsAGY = true
        let clock = AGYTestClock(fetchedAt)
        let provider = CountingFailureAGYProvider()
        let store = ExternalProviderStore(displaySettings: settings, now: { clock.date },
                                          providers: [.antigravity: provider])
        store.refreshSelected()
        for _ in 0..<100 {
            if await provider.count >= 1 { break }
            await Task.yield()
        }
        let firstCount = await provider.count
        XCTAssertEqual(firstCount, 1)
        store.refreshSelected()
        clock.date.addTimeInterval(299)
        store.refreshSelected()
        let waitingCount = await provider.count
        XCTAssertEqual(waitingCount, 1)
        clock.date.addTimeInterval(1)
        store.refreshSelected()
        for _ in 0..<100 {
            if await provider.count >= 2 { break }
            await Task.yield()
        }
        let finalCount = await provider.count
        XCTAssertEqual(finalCount, 2)
    }

    @MainActor
    func testAGYRestsWhileAsleepAndRefreshesOnceAfterWake() async throws {
        let suite = TestDefaults.suite("AGYWake")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        settings.showsAGY = true
        let clock = AGYTestClock(fetchedAt)
        let provider = CountingFailureAGYProvider()
        let store = ExternalProviderStore(displaySettings: settings, now: { clock.date }, claudeWakeDelay: 0.05,
                                          providers: [.antigravity: provider])
        defer { store.handleSystemWillSleep() }
        store.refreshSelected()
        for _ in 0..<100 {
            if await provider.count >= 1 { break }
            await Task.yield()
        }
        clock.date.addTimeInterval(600)
        store.handleSystemWillSleep()
        store.refreshOnTimer()
        for _ in 0..<100 { await Task.yield() }
        var count = await provider.count
        XCTAssertEqual(count, 1, "A dark wake tick must not start the AGY CLI")
        // Dark wake followed by sleep cancels the pending wake refresh.
        store.handleSystemDidWake()
        store.handleSystemWillSleep()
        try await Task.sleep(nanoseconds: 200_000_000)
        count = await provider.count
        XCTAssertEqual(count, 1)
        store.handleSystemDidWake()
        store.handleSystemDidWake()
        store.refreshOnTimer()
        for _ in 0..<100 { await Task.yield() }
        count = await provider.count
        XCTAssertEqual(count, 1, "An overdue tick right after wake still waits for the network")
        try await Task.sleep(nanoseconds: 300_000_000)
        count = await provider.count
        XCTAssertEqual(count, 2, "Repeated wake notifications collapse into one refresh")
    }

    @MainActor
    func testWakeRefreshKeepsAGYFiveMinuteSpacing() async throws {
        let suite = TestDefaults.suite("AGYWakeSpacing")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        settings.showsAGY = true
        let clock = AGYTestClock(fetchedAt)
        let provider = CountingFailureAGYProvider()
        let store = ExternalProviderStore(displaySettings: settings, now: { clock.date }, claudeWakeDelay: 0.05,
                                          providers: [.antigravity: provider])
        defer { store.handleSystemWillSleep() }
        store.refreshSelected()
        for _ in 0..<100 {
            if await provider.count >= 1 { break }
            await Task.yield()
        }
        clock.date.addTimeInterval(120)
        store.handleSystemWillSleep()
        store.handleSystemDidWake()
        try await Task.sleep(nanoseconds: 300_000_000)
        let count = await provider.count
        XCTAssertEqual(count, 1, "A short nap does not add an AGY request inside its five-minute spacing")
    }
}

@MainActor
private final class AGYTestClock {
    var date: Date
    init(_ date: Date) { self.date = date }
}

private actor CountingFailureAGYProvider: ExternalUsageProvider {
    let id: ExternalProviderID = .antigravity
    private(set) var count = 0
    func fetch() async throws -> ExternalUsageSnapshot {
        count += 1
        throw ExternalProviderError.connection
    }
}

private struct StubAGYProvider: ExternalUsageProvider {
    let id: ExternalProviderID = .antigravity
    let result: Result<ExternalUsageSnapshot, ExternalProviderError>
    func fetch() async throws -> ExternalUsageSnapshot { try result.get() }
}

private actor SequenceAGYProvider: ExternalUsageProvider {
    let id: ExternalProviderID = .antigravity
    private var results: [Result<ExternalUsageSnapshot, ExternalProviderError>]
    init(results: [Result<ExternalUsageSnapshot, ExternalProviderError>]) { self.results = results }
    func fetch() async throws -> ExternalUsageSnapshot { try results.removeFirst().get() }
}

private actor ControlledAGYProvider: ExternalUsageProvider {
    let id: ExternalProviderID = .antigravity
    private var continuation: CheckedContinuation<ExternalUsageSnapshot, Error>?
    private(set) var count = 0
    func fetch() async throws -> ExternalUsageSnapshot {
        count += 1
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func complete(_ result: Result<ExternalUsageSnapshot, ExternalProviderError>) async {
        while continuation == nil { await Task.yield() }
        let waiting = continuation
        continuation = nil
        waiting?.resume(with: result.mapError { $0 as Error })
    }
}

final class UsagePopoverCopyTests: XCTestCase {
    private let receivedAt = Date(timeIntervalSince1970: 1_793_400_000)

    private func snapshot(source: ExternalUsageSource, remaining: Double = 42) -> ExternalUsageSnapshot {
        ExternalUsageSnapshot(
            metrics: .quotas([QuotaMetric(name: "weekly", remainingPercent: remaining, resetsAt: nil)]),
            fetchedAt: receivedAt, source: source)
    }

    func testFooterAndAGYDirectSuccessWithNoStatusLineFeed() {
        XCTAssertEqual(UsagePopoverCopy.footer, "Codex · AGY · Claude 자동 갱신")
        let direct = snapshot(source: .directCLI)
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.success(direct)), "자동 갱신")
        XCTAssertEqual(UsagePopoverCopy.agyTimestamp(direct), "마지막 갱신 · \(CompactDateTime.string(for: receivedAt))")
        XCTAssertFalse(UsagePopoverCopy.agyTimestamp(direct).contains("상태줄"))
    }

    func testAGYFailureKeepsPriorDirectTimestampAndFallbackUsesReceiptTime() {
        let direct = snapshot(source: .directCLI)
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.failure(.timeout, previous: direct)), "갱신 지연")
        XCTAssertEqual(UsagePopoverCopy.agyTimestamp(direct), "마지막 갱신 · \(CompactDateTime.string(for: receivedAt))")
        let fallback = snapshot(source: .statusLine)
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.success(fallback)), "갱신 지연")
        XCTAssertEqual(UsagePopoverCopy.agyTimestamp(fallback), "마지막 수신 · \(CompactDateTime.string(for: receivedAt))")
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.failure(.staleData, previous: direct)), "갱신 지연")
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.failure(.noData, previous: nil)), "데이터 없음")
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.loading), "갱신 중")
        XCTAssertEqual(UsagePopoverCopy.agyDetail(.staleData), "최근 갱신이 지연되고 있습니다.")
    }

    func testClaudeFreshStaleAndAbsentStates() {
        let fresh = snapshot(source: .statusLine)
        XCTAssertEqual(UsagePopoverCopy.claudeStatus(.success(fresh)), "상태줄 데이터")
        XCTAssertEqual(UsagePopoverCopy.claudeStatus(.failure(.claudeStaleData, previous: fresh)),
                       "이전 데이터 · 갱신 지연")
        XCTAssertEqual(UsagePopoverCopy.claudeStatus(.failure(.noData, previous: nil)), "데이터 없음")
        XCTAssertEqual(UsagePopoverCopy.claudeStatus(.idle), "자동 갱신 대기")
        XCTAssertEqual(UsagePopoverCopy.claudeDetail(.claudeStaleData), "Claude Code 사용 시 갱신됩니다.")
        XCTAssertEqual(UsagePopoverCopy.claudeDetail(.setupRequired), "Claude Code 연결 설정을 확인하세요.")
    }
}
