import AppKit
import Foundation
import XCTest
@testable import Tokenly

final class UpdateCheckerTests: XCTestCase {
    private func release(_ tag: String, draft: Bool = false, prerelease: Bool = false,
                         url: String = "https://github.com/jbbdyee/Tokenly/releases/tag/v9") -> Data {
        Data("""
        {"tag_name":"\(tag)","html_url":"\(url)","draft":\(draft),"prerelease":\(prerelease),"body":"notes"}
        """.utf8)
    }

    func testVersionsCompareNumericallyAndIgnoreLeadingV() throws {
        let v = { (text: String) in try XCTUnwrap(AppVersion(text)) }
        XCTAssertLessThan(try v("0.5.1"), try v("0.6.0"))
        XCTAssertGreaterThan(try v("0.10.0"), try v("0.9.9"))
        XCTAssertEqual(try v("v0.6.0"), try v("0.6"))
        XCTAssertFalse(try v("0.6.0") > v("0.6.0"))
        XCTAssertNil(AppVersion("0.6.0-beta"))
        XCTAssertNil(AppVersion("latest"))
        XCTAssertNil(AppVersion("1..2"))
    }

    func testParseSkipsDraftsPreReleasesAndForeignLinks() throws {
        XCTAssertEqual(LatestRelease.parse(release("v0.6.0"))?.tag, "v0.6.0")
        XCTAssertNil(LatestRelease.parse(release("v0.6.0", draft: true)))
        XCTAssertNil(LatestRelease.parse(release("v0.6.0", prerelease: true)))
        XCTAssertNil(LatestRelease.parse(release("nightly")))
        XCTAssertNil(LatestRelease.parse(Data("not json".utf8)))
        let foreign = try XCTUnwrap(LatestRelease.parse(release("v0.6.0", url: "https://example.com/x")))
        XCTAssertEqual(foreign.url, LatestRelease.fallbackURL)
    }

    @MainActor
    func testNewerReleaseIsShownAndRemembered() async throws {
        let suite = TestDefaults.suite("UpdateNewer")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let data = release("v0.6.0")
        let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults) { data }
        await checker.checkIfDue()?.value
        XCTAssertEqual(checker.available?.tag, "v0.6.0")
        XCTAssertEqual(checker.lastOutcome, .available)
        // A relaunch within the day shows the remembered release without asking again.
        let relaunched = UpdateChecker(currentVersion: "0.5.1", defaults: defaults) {
            XCTFail("asked again within a day"); return data
        }
        XCTAssertEqual(relaunched.available?.tag, "v0.6.0")
        XCTAssertNil(relaunched.checkIfDue())
        // After updating the app, the same release is no longer news.
        XCTAssertNil(UpdateChecker(currentVersion: "0.6.0", defaults: defaults) { data }.available)
    }

    @MainActor
    func testSameOrOlderReleaseShowsNothing() async throws {
        let suite = TestDefaults.suite("UpdateSame")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        for tag in ["v0.5.1", "v0.5.0"] {
            defaults.removeObject(forKey: UpdateChecker.lastCheckKey)
            let data = release(tag)
            let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults) { data }
            await checker.checkIfDue()?.value
            XCTAssertNil(checker.available, tag)
            XCTAssertEqual(checker.lastOutcome, .upToDate, tag)
        }
    }

    @MainActor
    func testAsksAtMostOncePerDay() async throws {
        let suite = TestDefaults.suite("UpdateDaily")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var calls = 0
        let data = release("v0.5.1")
        let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults, now: { clock }) {
            calls += 1; return data
        }
        await checker.checkIfDue()?.value
        clock += 23 * 60 * 60
        XCTAssertNil(checker.checkIfDue())
        clock += 60 * 60
        await checker.checkIfDue()?.value
        XCTAssertEqual(calls, 2)
        clock -= 3 * 24 * 60 * 60 // Clock set back: check again rather than wait for days.
        await checker.checkIfDue()?.value
        XCTAssertEqual(calls, 3)
    }

    @MainActor
    func testFailureShowsNothingNewAndWaitsADay() async throws {
        let suite = TestDefaults.suite("UpdateFailure")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        var calls = 0
        let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults) {
            calls += 1; throw URLError(.notConnectedToInternet)
        }
        await checker.checkIfDue()?.value
        XCTAssertNil(checker.available)
        XCTAssertEqual(checker.lastOutcome, .failed)
        XCTAssertNotNil(checker.lastCheckAt)
        XCTAssertNil(checker.checkIfDue())
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testTurningOffHidesAndStopsChecking() async throws {
        let suite = TestDefaults.suite("UpdateOff")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        var calls = 0
        let data = release("v0.6.0")
        let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults) { calls += 1; return data }
        XCTAssertTrue(checker.isEnabled) // On by default.
        await checker.checkIfDue()?.value
        checker.isEnabled = false
        XCTAssertNil(checker.available)
        defaults.removeObject(forKey: UpdateChecker.lastCheckKey)
        let off = UpdateChecker(currentVersion: "0.5.1", defaults: defaults) { calls += 1; return data }
        XCTAssertFalse(off.isEnabled)
        XCTAssertNil(off.available)
        XCTAssertNil(off.checkIfDue())
        XCTAssertEqual(calls, 1)
        off.isEnabled = true // Turning it back on shows the remembered release and checks when due.
        XCTAssertEqual(off.available?.tag, "v0.6.0")
    }

    @MainActor
    func testRestsWhileAsleepAndChecksOnceAfterWake() async throws {
        let suite = TestDefaults.suite("UpdateSleep")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var calls = 0
        let data = release("v0.5.1")
        let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults, now: { clock },
                                    wakeNotifications: NotificationCenter(), wakeDelay: 0.05) {
            calls += 1; return data
        }
        await checker.checkIfDue()?.value
        clock += 25 * 60 * 60 // A day has passed: a check is due.
        checker.handleSystemWillSleep()
        XCTAssertNil(checker.checkOnTimer(), "A dark wake tick must not ask GitHub")
        // Dark wake followed by sleep cancels the pending wake check.
        checker.handleSystemDidWake()
        checker.handleSystemWillSleep()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(calls, 1)
        // A full wake skips the overdue tick and asks once after the delay.
        checker.handleSystemDidWake()
        XCTAssertNil(checker.checkOnTimer(), "No request before the network has had time to come up")
        for _ in 0..<40 where calls < 2 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(checker.lastOutcome, .upToDate)
        clock += 60
        XCTAssertNil(checker.checkOnTimer(), "Still at most once a day")
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testShortNapDoesNotAskBeforeADay() async throws {
        let suite = TestDefaults.suite("UpdateNap")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var calls = 0
        let data = release("v0.5.1")
        let center = NotificationCenter()
        let checker = UpdateChecker(currentVersion: "0.5.1", defaults: defaults, now: { clock },
                                    wakeNotifications: center, wakeDelay: 0.05) {
            calls += 1; return data
        }
        checker.start() // Asks once at launch, then listens to sleep and wake.
        for _ in 0..<40 where calls < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        clock += 2 * 60 * 60
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        for _ in 0..<40 where !checker.isSystemAsleep { await Task.yield() }
        XCTAssertTrue(checker.isSystemAsleep)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(checker.isSystemAsleep)
        XCTAssertEqual(calls, 1, "A two-hour nap does not add a GitHub request")
    }

    @MainActor
    func testUnreadableAppVersionNeverAsks() {
        let checker = UpdateChecker(currentVersion: nil, defaults: .standard) {
            XCTFail("asked without a version"); return Data()
        }
        XCTAssertNil(checker.checkIfDue())
    }
}

final class UpdateCheckCopyTests: XCTestCase {
    func testSettingsStatusSaysWhatHappened() throws {
        let now = Date()
        let release = LatestRelease(tag: "v0.6.0", url: LatestRelease.fallbackURL)
        XCTAssertTrue(UpdateCheckCopy.settingsStatus(isEnabled: false, lastCheckAt: now, outcome: .available,
                                                     available: release, now: now).hasPrefix("꺼짐"))
        XCTAssertTrue(UpdateCheckCopy.settingsStatus(isEnabled: true, lastCheckAt: nil, outcome: nil,
                                                     available: nil, now: now).hasSuffix("아직 확인하지 않았습니다."))
        XCTAssertTrue(UpdateCheckCopy.settingsStatus(isEnabled: true, lastCheckAt: now, outcome: .available,
                                                     available: release, now: now).hasSuffix("새 버전 v0.6.0 있음"))
        XCTAssertTrue(UpdateCheckCopy.settingsStatus(isEnabled: true, lastCheckAt: now, outcome: .upToDate,
                                                     available: nil, now: now).hasSuffix("최신 버전 사용 중"))
        XCTAssertTrue(UpdateCheckCopy.settingsStatus(isEnabled: true, lastCheckAt: now, outcome: .failed,
                                                     available: nil, now: now).contains("확인 실패"))
        XCTAssertEqual(UpdateCheckCopy.available(tag: "v0.6.1"), "새 버전 v0.6.1 출시 · 받으러 가기")
    }
}
