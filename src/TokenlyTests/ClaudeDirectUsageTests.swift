import XCTest
@testable import Tokenly

final class ClaudeDirectUsageTests: XCTestCase {
    private struct MockRunner: ClaudeUsageRunning {
        let response: Result<Data, ClaudeUsageRunnerError>
        func getUsage() async throws -> Data { try response.get() }
    }

    private let received = Date(timeIntervalSince1970: 1_800_000_000)

    private func parse(_ json: String) throws -> ClaudeDirectResult {
        try ClaudeDirectUsageParser.parse(Data(json.utf8), receivedAt: received)
    }

    func testBothWindowsConvertUsedToRemainingAndPreserveCompletionTime() throws {
        let result = try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":100,"resets_at":null},"seven_day":{"utilization":42.5,"resets_at":"2026-11-01T12:00:00Z"}}}"#)
        XCTAssertEqual(result.windows[.fiveHour]?.quota.remainingPercent, 0)
        XCTAssertNil(result.windows[.fiveHour]?.quota.resetsAt)
        XCTAssertEqual(result.windows[.sevenDay]?.quota.remainingPercent, 57.5)
        XCTAssertNotNil(result.windows[.sevenDay]?.quota.resetsAt)
        XCTAssertEqual(result.windows[.fiveHour]?.receivedAt, received)
        XCTAssertEqual(result.windows[.sevenDay]?.source, .directCLI)
    }

    func testMissingAndNullWindowsAreIndependent() throws {
        let missing = try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":30,"resets_at":null}}}"#)
        XCTAssertNotNil(missing.windows[.fiveHour])
        XCTAssertNil(missing.windows[.sevenDay])
        let null = try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":null,"seven_day":{"utilization":20,"resets_at":null}}}"#)
        XCTAssertNil(null.windows[.fiveHour])
        XCTAssertEqual(null.windows[.sevenDay]?.quota.remainingPercent, 80)
    }

    func testNullContainerIsDataUnavailable() {
        for json in [#"{"rate_limits_available":true,"rate_limits":null}"#,
                     #"{"rate_limits_available":true}"#,
                     #"{"rate_limits_available":true,"rate_limits":{"five_hour":null}}"#] {
            XCTAssertThrowsError(try parse(json)) { XCTAssertEqual($0 as? ExternalProviderError, .noData) }
        }
    }

    func testBadTypesAndOutOfRangeValuesRejectOnlyThatWindow() throws {
        for invalid in ["null", "true", #""25""#, "-1", "101", "{}"] {
            let json = #"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":\#(invalid),"resets_at":null},"seven_day":{"utilization":25,"resets_at":null}}}"#
            let result = try parse(json)
            XCTAssertNil(result.windows[.fiveHour], invalid)
            XCTAssertEqual(result.windows[.sevenDay]?.quota.remainingPercent, 75)
        }
        XCTAssertThrowsError(try parse("not json")) { XCTAssertEqual($0 as? ExternalProviderError, .invalidResponse) }
    }

    func testInvalidResetKeepsRemainingWithUnknownTime() throws {
        for reset in ["null", #""tomorrow""#, #""2026-11-01T12:00:00""#] {
            let json = #"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":35,"resets_at":\#(reset)}}}"#
            let result = try parse(json)
            XCTAssertEqual(result.windows[.fiveHour]?.quota.remainingPercent, 65)
            XCTAssertNil(result.windows[.fiveHour]?.quota.resetsAt)
        }
    }

    func testMockRunnerAndDisabledDefaultNeverLaunchSDK() async throws {
        let json = #"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":20,"resets_at":null}}}"#
        let provider = ClaudeDirectUsageProvider(runner: MockRunner(response: .success(Data(json.utf8))), now: { self.received })
        let result = try await provider.fetch()
        XCTAssertEqual(result.windows[.fiveHour]?.quota.remainingPercent, 80)
        do { _ = try await ClaudeDirectUsageProvider().fetch(); XCTFail("default runner must be disabled") }
        catch { XCTAssertEqual(error as? ClaudeUsageRunnerError, .unavailable) }
        for failure in [ClaudeUsageRunnerError.authenticationRequired, .permissionDenied,
                        .rateLimited, .timeout, .incompatibleSDK, .transport] {
            let failing = ClaudeDirectUsageProvider(runner: MockRunner(response: .failure(failure)))
            do { _ = try await failing.fetch(); XCTFail("mock failure expected") }
            catch { XCTAssertEqual(error as? ClaudeUsageRunnerError, failure) }
        }
    }

    func testFailureRetainsLastSuccessAndStatusLineFallbackKeepsItsOwnTime() throws {
        let first = try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":20,"resets_at":null}}}"#)
        var selection = ClaudeUsageSelection()
        selection.accept(first)
        selection.fail(.transport)
        XCTAssertEqual(selection.lastDirectSuccessAt, received)
        XCTAssertEqual(selection.lastDirectError, .transport)

        let statusTime = received.addingTimeInterval(100)
        let status = ExternalUsageSnapshot(metrics: .quotas([
            QuotaMetric(name: "5시간 한도", remainingPercent: 15, resetsAt: nil),
            QuotaMetric(name: "7일 한도", remainingPercent: 60, resetsAt: nil)
        ]), fetchedAt: statusTime)
        let fresh = selection.displayed(statusLine: status, now: statusTime,
                                        directMaxAge: 200)
        XCTAssertEqual(fresh[.fiveHour]?.value.source, .directCLI)
        XCTAssertEqual(fresh[.fiveHour]?.value.receivedAt, received)
        XCTAssertEqual(fresh[.sevenDay]?.value.source, .statusLine)
        XCTAssertEqual(fresh[.sevenDay]?.value.receivedAt, statusTime)

        let fallback = selection.displayed(statusLine: status, now: statusTime.addingTimeInterval(150),
                                           directMaxAge: 200)
        XCTAssertEqual(fallback[.fiveHour]?.value.source, .statusLine)
        XCTAssertEqual(fallback[.fiveHour]?.value.receivedAt, statusTime)
        let stale = selection.displayed(statusLine: status, now: statusTime.addingTimeInterval(1000),
                                        directMaxAge: 200)
        XCTAssertEqual(stale[.fiveHour]?.stale, true)
        XCTAssertEqual(stale[.fiveHour]?.value.receivedAt, statusTime)
    }

    func testPartialSuccessUpdatesOnlyReceivedWindowAndSuccessTime() throws {
        var selection = ClaudeUsageSelection()
        selection.accept(try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":10,"resets_at":null}}}"#))
        let secondAt = received.addingTimeInterval(20)
        let second = try ClaudeDirectUsageParser.parse(Data(#"{"rate_limits_available":true,"rate_limits":{"seven_day":{"utilization":30,"resets_at":null}}}"#.utf8), receivedAt: secondAt)
        selection.accept(second)
        XCTAssertEqual(selection.lastDirectSuccessAt, secondAt)
        XCTAssertEqual(selection.directWindows[.fiveHour]?.receivedAt, received)
        XCTAssertEqual(selection.directWindows[.sevenDay]?.receivedAt, secondAt)
    }

    // MARK: - v0.5.0 extras

    private let base = #""five_hour":{"utilization":20,"resets_at":null},"seven_day":{"utilization":40,"resets_at":null}"#

    func testExtrasAreNotReportedWhenTheResponseLacksTheirKeys() throws {
        let result = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + "}}")
        XCTAssertEqual(result.extras, ClaudeAccountExtras())
        XCTAssertEqual(ClaudeResetText.countText(result.extras.limitResets, now: received), nil)
        XCTAssertEqual(ClaudeResetText.detailLines(result.extras.limitResets, now: received), [])
    }

    /// v0.6.0 said "현재 초기화 없음" here while the Claude app listed a free reset: nothing read is unknown.
    /// Unknown (nil) shows the one-line link to Claude's usage page instead of a count or an explanation.
    func testNullResetKeysAreUnknownAndShowOnlyTheLink() throws {
        let result = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base +
                               #","cedar_ember":null,"juniper_tide":null,"extra_usage":{"is_enabled":false,"utilization":null}}}"#)
        XCTAssertEqual(result.extras.limitResets, .blank)
        XCTAssertEqual(ClaudeResetText.countText(result.extras.limitResets, now: received), nil)
        XCTAssertEqual(ClaudeResetText.detailLines(result.extras.limitResets, now: received), [])
        XCTAssertEqual(ClaudeResetText.link, "Claude에서 확인 ↗")
        XCTAssertEqual(ClaudeResetText.usagePage.absoluteString, "https://claude.ai/settings/usage")
        XCTAssertEqual(result.extras.extraUsage, ClaudeExtraUsage(isEnabled: false, usedPercent: nil))
        XCTAssertEqual(ClaudeResetText.extraUsageText(result.extras.extraUsage!), "꺼짐")
    }

    func testGrantsCountOnlyUsableResetsAndListSoonestDeadlineFirst() throws {
        let zone = TimeZone(identifier: "Asia/Seoul")!
        let late = "2027-01-20T00:00:00Z", soon = "2027-01-10T00:00:00Z", past = "2027-01-01T00:00:00Z"
        let result = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + #","cedar_ember":{"eligible":true,"grants":["# +
            #"{"label":"Thanks","resets_total":2,"resets_left":2,"ends_at":"\#(late)","paused":false},"# +
            #"{"label":null,"resets_total":1,"resets_left":1,"ends_at":"\#(soon)","paused":true},"# +
            #"{"label":"Old","resets_total":1,"resets_left":1,"ends_at":"\#(past)"},"# +
            #"{"label":"Used","resets_total":1,"resets_left":0,"ends_at":null},"# +
            #"{"label":"Bad","resets_left":-1}]},"juniper_tide":null}}"#)
        let now = ISO8601DateFormatter().date(from: "2027-01-05T00:00:00Z")!
        let resets = result.extras.limitResets
        XCTAssertEqual(resets.usableCount(now: now), 3)
        XCTAssertEqual(ClaudeResetText.countText(resets, now: now), "3회 사용 가능")
        XCTAssertEqual(ClaudeResetText.detailLines(resets, now: now, timeZone: zone), [
            "1번째 초기화 1회 · 사용 기한 1월 10일 오전 9:00 · 일시 중지",
            "Thanks 2회 · 사용 기한 1월 20일 오전 9:00",
        ])
    }

    func testSessionResetOfferIsShownOnlyWhenEligible() throws {
        func resets(_ tide: String) throws -> ClaudeLimitResets {
            try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + #","juniper_tide":"# + tide + "}}")
                .extras.limitResets
        }
        let zone = TimeZone(identifier: "Asia/Seoul")!
        let now = ISO8601DateFormatter().date(from: "2027-01-05T00:00:00Z")!
        let available = try resets(#"{"eligible":true,"available":true,"resets_per_week":1}"#)
        XCTAssertEqual(ClaudeResetText.countText(available, now: now), "세션 초기화 가능")
        XCTAssertEqual(ClaudeResetText.detailLines(available, now: now),
                       ["세션 한도 초기화: 지금 사용 가능"])
        let later = try resets(#"{"eligible":true,"available":false,"next_available_at":"2027-01-07T03:00:00Z"}"#)
        XCTAssertEqual(ClaudeResetText.countText(later, now: now), nil)
        XCTAssertEqual(ClaudeResetText.detailLines(later, now: now, timeZone: zone),
                       ["세션 한도 초기화: 1월 7일 오후 12:00 이후 가능"])
        let ineligible = try resets(#"{"eligible":false,"available":true}"#)
        XCTAssertEqual(ineligible, .blank)
    }

    func testResetsAreNoneOnlyWhenEveryReadGrantIsUsedOrExpired() throws {
        let now = ISO8601DateFormatter().date(from: "2027-01-05T00:00:00Z")!
        let spent = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + #","cedar_ember":{"grants":["# +
            #"{"resets_left":0,"ends_at":null},{"resets_left":1,"ends_at":"2027-01-01T00:00:00Z"}]}}}"#)
        XCTAssertEqual(ClaudeResetText.countText(spent.extras.limitResets, now: now), "현재 초기화 없음")
        XCTAssertEqual(ClaudeResetText.detailLines(spent.extras.limitResets, now: now), [])
        // A grant in a shape Tokenly cannot read (no `resets_left`) is dropped, so the answer is unknown.
        let unreadable = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + #","cedar_ember":{"grants":["# +
            #"{"label":"전체 초기화","left":1,"expires_at":"2027-01-10T00:00:00Z"}]}}}"#)
        XCTAssertEqual(ClaudeResetText.countText(unreadable.extras.limitResets, now: now), nil)
        XCTAssertEqual(ClaudeResetText.detailLines(unreadable.extras.limitResets, now: now), [])
        // Something other than an object or null is also unreadable, so unknown.
        let odd = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + #","cedar_ember":[1]}}"#)
        XCTAssertEqual(odd.extras.limitResets, .empty)
        XCTAssertEqual(ClaudeResetText.countText(odd.extras.limitResets, now: now), nil)
        XCTAssertEqual(ClaudeResetText.detailLines(odd.extras.limitResets, now: now), [])
    }

    func testModelWindowsAndExtraUsagePercent() throws {
        let result = try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base +
            #","seven_day_opus":{"utilization":75,"resets_at":"2027-01-10T00:00:00Z"},"seven_day_sonnet":null,"# +
            #""extra_usage":{"is_enabled":true,"utilization":12.6}}}"#)
        XCTAssertEqual(result.extras.modelWindows.map(\.name), ["7일 Opus 한도"])
        XCTAssertEqual(result.extras.modelWindows.first?.remainingPercent, 25)
        XCTAssertEqual(ClaudeResetText.extraUsageText(result.extras.extraUsage!), "켜짐 · 월 한도 13% 사용")
        XCTAssertEqual(ClaudeResetText.extraUsageText(ClaudeExtraUsage(isEnabled: nil, usedPercent: nil)), "설정 없음")
        // Model windows never become 5h/7d quotas, so the menu bar and summary stay unchanged.
        XCTAssertEqual(Set(result.windows.keys), [.fiveHour, .sevenDay])
    }

    func testEmptyFiveHourWindowYieldsToFreshStatusLineWithUpcomingReset() throws {
        var selection = ClaudeUsageSelection()
        selection.accept(try parse(#"{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":59,"resets_at":null}}}"#))
        let reset = received.addingTimeInterval(4 * 3600)
        func feed(_ resetsAt: Date?, at: Date) -> ExternalUsageSnapshot {
            ExternalUsageSnapshot(metrics: .quotas([QuotaMetric(name: "5시간 한도", remainingPercent: 88, resetsAt: resetsAt)]),
                                  fetchedAt: at)
        }
        let now = received.addingTimeInterval(60)
        let chosen = selection.displayed(statusLine: feed(reset, at: received.addingTimeInterval(-300)), now: now,
                                         directMaxAge: 900)
        XCTAssertEqual(chosen[.fiveHour]?.value.source, .statusLine)
        XCTAssertEqual(chosen[.fiveHour]?.value.quota.remainingPercent, 88)
        XCTAssertEqual(chosen[.sevenDay]?.value.source, .directCLI)
        // Without a fresh, future reset the direct value is kept as before.
        for statusLine in [feed(nil, at: received), feed(received.addingTimeInterval(-10), at: received),
                           feed(reset, at: received.addingTimeInterval(-3600))] {
            XCTAssertEqual(selection.displayed(statusLine: statusLine, now: now, directMaxAge: 900)[.fiveHour]?.value.source,
                           .directCLI)
        }
    }

    func testExtrasFollowDirectFreshness() throws {
        var selection = ClaudeUsageSelection()
        selection.accept(try parse(#"{"rate_limits_available":true,"rate_limits":{"# + base + #","cedar_ember":null}}"#))
        XCTAssertEqual(selection.extras(now: received.addingTimeInterval(900), directMaxAge: 900)?.limitResets, .blank)
        XCTAssertNil(selection.extras(now: received.addingTimeInterval(901), directMaxAge: 900))
    }
}
