import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Tokenly

final class TokenlyTests: XCTestCase {
    @MainActor
    func testAdditionalProviderVisibilityPersists() throws {
        let suite = TestDefaults.suite("Providers")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        XCTAssertFalse(settings.showsAGY)
        XCTAssertFalse(settings.showsOpenAIAPI)
        settings.showsCodex = false
        settings.showsAGY = true
        settings.showsOpenAIAPI = true
        let reloaded = ProviderDisplaySettings(defaults: defaults)
        XCTAssertEqual(reloaded.visibleSupportedProviders, ["Google Antigravity"])
        XCTAssertTrue(reloaded.showsOpenAIAPI) // Persisted preference is retained while integration is paused.
        reloaded.showsAGY = false
        reloaded.showsOpenAIAPI = false
        XCTAssertTrue(reloaded.visibleSupportedProviders.isEmpty)
    }

    @MainActor
    func testAccordionDefaultsPersistIndependentlyOfVisibility() throws {
        let suite = TestDefaults.suite("Accordion")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        XCTAssertTrue(settings.codexExpanded)
        XCTAssertFalse(settings.agyExpanded)
        settings.codexExpanded = false
        settings.agyExpanded = true
        settings.showsCodex = false
        let reloaded = ProviderDisplaySettings(defaults: defaults)
        XCTAssertFalse(reloaded.codexExpanded)
        XCTAssertTrue(reloaded.agyExpanded)
        XCTAssertFalse(reloaded.showsCodex)
        XCTAssertFalse(reloaded.showsAGY)
        reloaded.showsAGY = true
        XCTAssertEqual(reloaded.visibleSupportedProviders, ["Google Antigravity"])
        reloaded.showsCodex = true
        XCTAssertEqual(reloaded.visibleSupportedProviders, ["Codex", "Google Antigravity"])
        XCTAssertFalse(reloaded.codexExpanded)
        XCTAssertTrue(reloaded.agyExpanded)
        reloaded.agyExpanded = false
        XCTAssertFalse(ProviderDisplaySettings(defaults: defaults).agyExpanded)
    }

    func testAGYPopoverShowsOnlyGeminiAndPreservesOtherBucketForInfo() {
        let quotas = [
            QuotaMetric(name: "3p-weekly", remainingPercent: 100, resetsAt: nil),
            QuotaMetric(name: "gemini-weekly", remainingPercent: 0, resetsAt: nil)
        ]
        XCTAssertEqual(AGYPopoverPresentation.geminiQuota(in: quotas), quotas[1])
        XCTAssertEqual(AGYPopoverPresentation.infoOrder(quotas[1].name), 0)
        XCTAssertEqual(AGYPopoverPresentation.infoOrder(quotas[0].name), 1)
        XCTAssertTrue(AGYQuotaSummary.hasExhaustedBucket(quotas))
        let exhausted = ExternalUsageSnapshot(metrics: .quotas(quotas), fetchedAt: Date(), source: .directCLI)
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.success(exhausted)), "일부 한도 소진")
        XCTAssertNil(AGYPopoverPresentation.geminiQuota(in: [quotas[0]]))
        XCTAssertEqual(AGYPopoverPresentation.missingGeminiMessage(for: [quotas[0]]),
                       "Gemini 한도 정보 없음 · 다른 항목은 정보(i)에서 확인")
        let otherOnly = ExternalUsageSnapshot(metrics: .quotas([quotas[0]]), fetchedAt: Date(), source: .directCLI)
        XCTAssertEqual(UsagePopoverCopy.agyStatus(.success(otherOnly)), "자동 갱신")
        XCTAssertEqual(AGYPopoverPresentation.missingGeminiMessage(for: []), "데이터 없음")
    }

    @MainActor
    func testCollapsedAGYStillRefreshesWhenVisible() async throws {
        let suite = TestDefaults.suite("CollapsedRefresh")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        settings.showsAGY = true
        XCTAssertFalse(settings.agyExpanded)
        let provider = CountingExternalProvider()
        let store = ExternalProviderStore(displaySettings: settings, providers: [.antigravity: provider])
        store.refreshSelected()
        for _ in 0..<20 {
            if case .success = store.state(for: .antigravity) { break }
            await Task.yield()
        }
        let firstCount = await provider.fetchCount
        XCTAssertEqual(firstCount, 1)
        settings.showsAGY = false
        store.refreshSelected()
        let secondCount = await provider.fetchCount
        XCTAssertEqual(secondCount, 1)
    }

    func testAGYOfficialQuotaFieldsAndStaleState() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        let stamp = ISO8601DateFormatter().string(from: now)
        let data = Data("""
        {"captured_at":"\(stamp)","quota":{"gemini-weekly":{"remaining_fraction":0.25,"reset_time":"2026-10-23T01:00:00Z"},"bad":{"remaining_fraction":1.4}},"email":"ignored@example.com"}
        """.utf8)
        let snapshot = try AGYQuotaParser.parse(data, now: now)
        guard case .quotas(let quotas) = snapshot.metrics else { return XCTFail("Expected quotas") }
        XCTAssertEqual(quotas.count, 1)
        XCTAssertEqual(quotas[0].remainingPercent, 25)
        XCTAssertNotNil(quotas[0].resetsAt)
        XCTAssertThrowsError(try AGYQuotaParser.parse(data, now: now.addingTimeInterval(901))) {
            XCTAssertEqual($0 as? ExternalProviderError, .staleData)
        }
    }

    func testAGYZeroQuotaIsValidButOldFeedIsStale() throws {
        let received = Date(timeIntervalSince1970: 1_792_700_000)
        let stamp = ISO8601DateFormatter().string(from: received)
        let data = Data("""
        {"captured_at":"\(stamp)","quota":{"gemini-weekly":{"remaining_fraction":0,"reset_time":null},"3p-weekly":{"remaining_fraction":1,"reset_time":null}}}
        """.utf8)
        let fresh = try AGYQuotaParser.parse(data, now: received.addingTimeInterval(899))
        guard case .quotas(let quotas) = fresh.metrics else { return XCTFail("Expected quotas") }
        XCTAssertEqual(quotas.map(\.remainingPercent).sorted(), [0, 100])
        XCTAssertThrowsError(try AGYQuotaParser.parse(data, now: received.addingTimeInterval(901))) {
            XCTAssertEqual($0 as? ExternalProviderError, .staleData)
        }
        XCTAssertTrue(ExternalProviderError.staleData.message.contains("15분"))
    }

    func testAGYRequiresConfiguredFeed() async {
        let provider = AGYStatusLineProvider(fileURL: URL(fileURLWithPath: "/nonexistent/tokenly/agy-quota.json"))
        do { _ = try await provider.fetch(); XCTFail("Expected setupRequired") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .setupRequired) }
    }

    func testClaudeRequiresOfficialStatusLineFeed() async {
        let provider = ClaudeSubscriptionProvider(fileURL: URL(fileURLWithPath: "/nonexistent/tokenly/claude-quota.json"))
        do { _ = try await provider.fetch(); XCTFail("Expected setupRequired") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .setupRequired) }
    }

    func testClaudeQuotaParserUsesOnlyValidIndependentWindows() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        let captured = ISO8601DateFormatter().string(from: now)
        let data = Data("""
        {"captured_at":"\(captured)","rate_limits":{"five_hour":{"used_percentage":0,"resets_at":1792703600},"seven_day":{"used_percentage":100,"resets_at":1793300000},"spend_limit":{"used_percentage":12}},"email":"ignored@example.com"}
        """.utf8)
        let snapshot = try ClaudeQuotaParser.parse(data, now: now)
        guard case .quotas(let quotas) = snapshot.metrics else { return XCTFail("Expected quotas") }
        XCTAssertEqual(quotas.map(\.remainingPercent), [100, 0])
        XCTAssertEqual(quotas.map(\.name), ["5시간 한도", "7일 한도"])
        XCTAssertEqual(snapshot.fetchedAt, now)
        XCTAssertNotNil(quotas[0].resetsAt)
    }

    func testClaudeMissingExpiredAndInvalidWindowsAreNotZero() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        let captured = ISO8601DateFormatter().string(from: now)
        let partial = Data("""
        {"captured_at":"\(captured)","rate_limits":{"five_hour":{"used_percentage":35,"resets_at":1792703600},"seven_day":{"used_percentage":101,"resets_at":1793300000}}}
        """.utf8)
        let snapshot = try ClaudeQuotaParser.parse(partial, now: now)
        guard case .quotas(let quotas) = snapshot.metrics else { return XCTFail("Expected quotas") }
        XCTAssertEqual(quotas.count, 1)
        XCTAssertEqual(quotas[0].remainingPercent, 65)
        let expired = Data("""
        {"captured_at":"\(captured)","rate_limits":{"five_hour":{"used_percentage":35,"resets_at":1792690000}}}
        """.utf8)
        XCTAssertThrowsError(try ClaudeQuotaParser.parse(expired, now: now)) {
            XCTAssertEqual($0 as? ExternalProviderError, .noData)
        }
        let absent = Data("{\"captured_at\":\"\(captured)\",\"rate_limits\":{}}".utf8)
        XCTAssertThrowsError(try ClaudeQuotaParser.parse(absent, now: now)) {
            XCTAssertEqual($0 as? ExternalProviderError, .noData)
        }
    }

    func testClaudeStaleThenFreshReceipt() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        func receipt(_ date: Date) -> Data {
            let stamp = ISO8601DateFormatter().string(from: date)
            return Data("{\"captured_at\":\"\(stamp)\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":20,\"resets_at\":1792703600}}}".utf8)
        }
        XCTAssertThrowsError(try ClaudeQuotaParser.parse(receipt(now), now: now.addingTimeInterval(901))) {
            XCTAssertEqual($0 as? ExternalProviderError, .claudeStaleData)
        }
        XCTAssertEqual(try ClaudeQuotaParser.parse(receipt(now.addingTimeInterval(901)),
                                                     now: now.addingTimeInterval(901)).fetchedAt,
                       now.addingTimeInterval(901))
    }

    @MainActor
    func testClaudeVisibilityAndAccordionPersist() throws {
        let suite = TestDefaults.suite("Claude")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        XCTAssertFalse(settings.showsClaude)
        XCTAssertFalse(settings.claudeExpanded)
        settings.showsClaude = true
        settings.claudeExpanded = true
        let reloaded = ProviderDisplaySettings(defaults: defaults)
        XCTAssertTrue(reloaded.showsClaude)
        XCTAssertTrue(reloaded.claudeExpanded)
        XCTAssertEqual(reloaded.visibleSupportedProviders, ["Codex", "Claude"])
    }

    @MainActor
    func testPopoverProviderOrderIsCodexClaudeAGY() throws {
        let suite = TestDefaults.suite("Order")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        settings.showsCodex = true
        settings.showsAGY = true
        settings.showsClaude = true
        XCTAssertEqual(ProviderDisplaySettings(defaults: defaults).visibleSupportedProviders,
                       ["Codex", "Claude", "Google Antigravity"])
    }

    func testOpenAIReportsTokenAndCostTotalsWithoutModelCall() async throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        var paths: [String] = []
        let provider = OpenAIAPIUsageProvider(keys: StubAdminKeyStore(key: "sk-admin-test-key"), now: { now }) { request in
            paths.append(request.url!.path)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertTrue(request.url!.path.hasPrefix("/v1/organization/"))
            let body: String = request.url!.path.hasSuffix("/costs")
                ? #"{"data":[{"results":[{"amount":{"value":1.25,"currency":"usd"}}]}],"has_more":false,"next_page":null}"#
                : #"{"data":[{"results":[{"input_tokens":120,"output_tokens":30}]}],"has_more":false,"next_page":null}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let value = try await provider.fetch()
        guard case .api(let day, let month) = value.metrics else { return XCTFail("Expected API totals") }
        XCTAssertEqual(day, APITotals(inputTokens: 120, outputTokens: 30, costUSD: 1.25))
        XCTAssertEqual(month, day)
        XCTAssertEqual(paths.count, 4)
    }

    func testOpenAIMissingAdminKeyAndPermissionError() async {
        let missing = OpenAIAPIUsageProvider(keys: StubAdminKeyStore(key: nil), request: { _ in XCTFail("No request without key"); throw ExternalProviderError.connection })
        do { _ = try await missing.fetch(); XCTFail("Expected authenticationRequired") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .authenticationRequired) }

        let regularKey = OpenAIAPIUsageProvider(keys: StubAdminKeyStore(key: "sk-regular-key"), request: { _ in
            XCTFail("A regular key must not call admin endpoints")
            throw ExternalProviderError.connection
        })
        do { _ = try await regularKey.fetch(); XCTFail("Expected permissionDenied") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .permissionDenied) }

        let denied = OpenAIAPIUsageProvider(keys: StubAdminKeyStore(key: "sk-admin-test-key"), request: { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
        })
        do { _ = try await denied.fetch(); XCTFail("Expected permissionDenied") }
        catch { XCTAssertEqual(error as? ExternalProviderError, .permissionDenied) }
    }

    func testOpenAITimeoutDoesNotExposeCredential() async {
        let provider = OpenAIAPIUsageProvider(keys: StubAdminKeyStore(key: "sk-admin-secret-test-key"), request: { _ in
            throw URLError(.timedOut)
        })
        do { _ = try await provider.fetch(); XCTFail("Expected timeout") }
        catch {
            XCTAssertEqual(error as? ExternalProviderError, .timeout)
            XCTAssertFalse(String(describing: error).contains("sk-admin-secret-test-key"))
        }
    }

    @MainActor
    func testProviderVisibilityPersistsAndDefaultsToShown() throws {
        let suite = TestDefaults.suite("ProviderVisibility")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let initial = ProviderDisplaySettings(defaults: defaults)
        XCTAssertTrue(initial.showsCodex)
        XCTAssertEqual(initial.visibleSupportedProviders, ["Codex"])
        initial.showsCodex = false
        let reloaded = ProviderDisplaySettings(defaults: defaults)
        XCTAssertFalse(reloaded.showsCodex)
        XCTAssertTrue(reloaded.visibleSupportedProviders.isEmpty)
        reloaded.showsCodex = true
        XCTAssertEqual(ProviderDisplaySettings(defaults: defaults).visibleSupportedProviders, ["Codex"])
    }

    @MainActor
    func testSettingsWindowReusesVisibleWindow() {
        let manager = SettingsWindowManager()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 250),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        manager.window = window
        window.orderFront(nil)
        var opens = 0
        manager.show { opens += 1 }
        XCTAssertEqual(opens, 0)
        window.orderOut(nil)
        manager.show { opens += 1 }
        XCTAssertEqual(opens, 1)
    }

    func testTwoWindowsFromCodexBucket() throws {
        let data = Data("""
        {"id":2,"result":{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1792700000},"secondary":{"usedPercent":63,"windowDurationMins":10080,"resetsAt":1793100000}}}}}
        """.utf8)
        let snapshot = try CodexRateLimitParser.parse(data)
        XCTAssertEqual(snapshot.windows.count, 2)
        XCTAssertEqual(snapshot.window(.fiveHours)?.remainingPercent, 88)
        XCTAssertEqual(snapshot.window(.sevenDays)?.remainingPercent, 37)
        XCTAssertNotNil(snapshot.window(.fiveHours)?.resetsAt)
    }

    func testPartialAndInvalidWindows() throws {
        let data = Data("""
        {"id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":101,"windowDurationMins":300,"resetsAt":null},"secondary":{"usedPercent":42.5,"windowDurationMins":10080,"resetsAt":null}}}}
        """.utf8)
        let snapshot = try CodexRateLimitParser.parse(data)
        XCTAssertNil(snapshot.window(.fiveHours))
        XCTAssertEqual(snapshot.window(.sevenDays)?.remainingPercent, 57.5)
        XCTAssertNil(snapshot.window(.sevenDays)?.resetsAt)
    }

    func testDefaultBucketWithoutLimitId() throws {
        let data = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":null}}}}"#.utf8)
        let snapshot = try CodexRateLimitParser.parse(data)
        XCTAssertEqual(snapshot.window(.fiveHours)?.remainingPercent, 75)
    }

    func testEmptyAndMalformedResponses() throws {
        let empty = Data(#"{"id":2,"result":{"rateLimits":null}}"#.utf8)
        XCTAssertTrue(try CodexRateLimitParser.parse(empty).windows.isEmpty)
        XCTAssertThrowsError(try CodexRateLimitParser.parse(Data("not-json".utf8))) {
            XCTAssertEqual($0 as? UsageProviderError, .invalidResponse)
        }
    }

    func testReadErrorIsNotDataAbsence() {
        let data = Data(#"{"id":2,"error":{"code":-32000,"message":"chatgpt login required"}}"#.utf8)
        XCTAssertThrowsError(try CodexRateLimitParser.parse(data)) {
            XCTAssertEqual($0 as? UsageProviderError,
                           .requestFailed(CodexRequestError(code: -32000, reason: "chatgpt login required")))
        }
    }

    /// v0.6.0 threw Codex's reason away ("로그인 상태와 실행 환경을 확인해 주세요" only).
    func testCodexRequestErrorShowsReasonOrUpdateHintAndPath() {
        var rejected = CodexRequestError(code: -32000, reason: "rate limits require ChatGPT sign-in")
        rejected.cliPath = "~/.npm-global/bin/codex"
        XCTAssertEqual(UsageProviderError.requestFailed(rejected).userMessage,
                       "Codex가 사용량 요청을 거절했습니다: rate limits require ChatGPT sign-in\n사용한 codex: ~/.npm-global/bin/codex")
        XCTAssertEqual(CodexRequestError(code: -32601, reason: "Method not found").userMessage,
                       "Codex CLI가 사용량 요청을 지원하지 않습니다. Codex CLI를 업데이트해 주세요.")
        XCTAssertTrue(CodexRequestError(code: -32600, reason: "unknown variant `account/rateLimits/read`").isUnsupported)
        XCTAssertEqual(CodexRequestError().userMessage,
                       "Codex 사용량 요청에 실패했습니다. 로그인 상태와 실행 환경을 확인해 주세요.")
        XCTAssertEqual(CodexRequestError.displayPath("/Users/a/.local/bin/codex", home: "/Users/a"), "~/.local/bin/codex")
        XCTAssertEqual(CodexRequestError.displayPath("/opt/homebrew/bin/codex", home: "/Users/a"), "/opt/homebrew/bin/codex")
    }

    /// v0.6.1 cut the reason at 120 characters before `token_revoked`, and titled every failure "연결 오류".
    func testExpiredCodexLoginIsFoundBeforeTheReasonIsCut() {
        let long = "failed to fetch codex rate limits: unexpected status " + String(repeating: "x ", count: 50)
            + " 401 Unauthorized: {\"error\":{\"code\":\"token_revoked\"}}"
        var expired = CodexRequestError(code: -32603, reason: long)
        XCTAssertFalse(expired.reason!.contains("token_revoked"))
        XCTAssertTrue(expired.needsLogin)
        expired.cliPath = "~/.local/bin/codex"
        XCTAssertEqual(expired.userMessage, "Codex 로그인이 만료됐습니다 · 터미널에서 codex login\n사용한 codex: ~/.local/bin/codex")
        XCTAssertTrue(CodexRequestError(reason: "Your access token could not be refreshed\nInvalidated OAuth token").needsLogin)
        XCTAssertTrue(CodexRequestError(code: 401).needsLogin)
        for other in ["rate limits require ChatGPT sign-in", "request id 14012 failed", "chatgpt login required"] {
            XCTAssertFalse(CodexRequestError(code: -32000, reason: other).needsLogin, other)
        }
    }

    /// v0.6.4 said "거절했습니다" with the raw English reason while Wi-Fi was off (seen 2026-12-28).
    func testUnreachableCodexServerIsNotShownAsARejection() {
        let message = "failed to fetch codex rate limits: error sending request for url (https://chatgpt.com/backend-api/wham/usage)"
        var offline = CodexRequestError(rpcError: ["code": -32603, "message": message])
        offline.cliPath = "/opt/homebrew/bin/codex"
        XCTAssertEqual(UsageProviderError.requestFailed(offline).userMessage,
                       "Codex 서버에 연결하지 못했습니다. 인터넷 연결을 확인해 주세요.")
        XCTAssertFalse(offline.needsLogin)

        for answered in ["rate limits require ChatGPT sign-in",
                         "failed to fetch codex rate limits: unexpected status 429 Too Many Requests"] {
            let error = CodexRequestError(code: -32603, reason: answered)
            XCTAssertFalse(error.isUnreachable, answered)
            XCTAssertEqual(error.userMessage, "Codex가 사용량 요청을 거절했습니다: \(answered)")
        }
        XCTAssertTrue(CodexRequestError(code: 401, reason: message).userMessage.hasPrefix("Codex 로그인이 만료됐습니다"))
    }

    func testCodexReasonIsOneShortLineWithPrivateTextMasked() {
        let token = String(repeating: "a1B2", count: 10)
        let reason = CodexRequestError.sanitize("signed in as me@example.com   key \(token)\nsecond line")
        XCTAssertEqual(reason, "signed in as (이메일) key (가림)")
        let long = CodexRequestError.sanitize(String(repeating: "word ", count: 60))!
        XCTAssertEqual(long.count, CodexRequestError.reasonLimit + 1)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertNil(CodexRequestError.sanitize("  \n "))
    }

    /// A stand-in `codex` that answers `initialize`, then rejects the rate-limit read.
    func testRejectedReadReportsReasonAndTheCodexThatWasRun() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenly-codex-reject-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("codex")
        try #"""
        #!/bin/sh
        read line
        echo '{"id":1,"result":{}}'
        read line
        read line
        echo '{"id":2,"error":{"code":-32000,"message":"not signed in with ChatGPT"}}'
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        do {
            _ = try await CodexUsageProvider(executableURL: script, timeout: 10).fetch()
            XCTFail("expected a rejected request")
        } catch let error as UsageProviderError {
            XCTAssertEqual(error, .requestFailed(CodexRequestError(code: -32000, reason: "not signed in with ChatGPT",
                                                                   cliPath: CodexRequestError.displayPath(script.path))))
        }
    }

    func testMissingCLIIsHandled() async {
        let provider = CodexUsageProvider(executableURL: URL(fileURLWithPath: "/nonexistent/tokenly/codex"))
        do {
            _ = try await provider.fetch()
            XCTFail("Expected missing executable")
        } catch {
            XCTAssertEqual(error as? UsageProviderError, .cliUnavailable)
        }
    }

    /// 0.2.0: the version Tokenly reports to `codex app-server` is the app's own version, not a fixed string.
    func testCodexClientVersionIsTheAppVersion() throws {
        let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertEqual(CodexUsageProvider.clientVersion, version)
        XCTAssertNotNil(version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression), version)
    }

    func testCLIResolutionUsesPath() {
        let url = CodexUsageProvider.findCLI(environment: ["PATH": "/example/bin"],
                                            isExecutable: { $0 == "/example/bin/codex" })
        XCTAssertEqual(url?.path, "/example/bin/codex")
        let missing = CodexUsageProvider.findCLI(environment: ["PATH": ""], isExecutable: { _ in false })
        XCTAssertNil(missing)
    }

    func testCLIResolutionWithoutFinderPathUsesKnownLocations() {
        let home = "/Users/example"
        let url = CodexUsageProvider.findCLI(environment: ["PATH": "/usr/bin", "HOME": home],
                                            isExecutable: { $0 == "/opt/homebrew/bin/codex" })
        XCTAssertEqual(url?.path, "/opt/homebrew/bin/codex")
        let local = CodexUsageProvider.findCLI(environment: ["PATH": "", "HOME": home],
                                              isExecutable: { $0 == home + "/.local/bin/codex" })
        XCTAssertEqual(local?.path, home + "/.local/bin/codex")
    }

    @MainActor
    func testLoginItemExplicitEnableDisableAndFailure() {
        let fake = FakeLoginItemController()
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/Applications/Tokenly.app"))
        XCTAssertEqual(manager.state, .off)
        XCTAssertEqual(fake.registerCalls, 0)
        manager.setEnabled(true)
        XCTAssertEqual(fake.registerCalls, 1)
        XCTAssertEqual(manager.state, .on)
        manager.setEnabled(false)
        XCTAssertEqual(fake.unregisterCalls, 1)
        XCTAssertEqual(manager.state, .off)
        fake.fail = true
        manager.setEnabled(true)
        XCTAssertEqual(manager.state, .off)
        XCTAssertNotNil(manager.errorMessage)
    }

    @MainActor
    func testLoginItemCannotRegisterFromDevelopmentBuild() {
        let fake = FakeLoginItemController()
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/private/tmp/Tokenly.app"))
        manager.setEnabled(true)
        XCTAssertEqual(fake.registerCalls, 0)
        XCTAssertFalse(manager.isInstalled)
        XCTAssertNotNil(manager.errorMessage)
    }

    @MainActor
    func testLoginItemNotFoundOnInstalledAppAllowsRegisterAttempt() {
        let fake = FakeLoginItemController()
        fake.state = .unavailable                      // SMAppService.mainApp.status == .notFound
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/Applications/Tokenly.app"))
        XCTAssertEqual(manager.state, .unavailable)    // not silently treated as .off
        XCTAssertTrue(manager.canChange)
        XCTAssertFalse(manager.isEnabled)
        XCTAssertTrue(manager.statusMessage.contains("켜면 등록을 시도합니다"))
        manager.setEnabled(true)
        XCTAssertEqual(fake.registerCalls, 1)
        XCTAssertEqual(manager.state, .on)
        XCTAssertTrue(manager.isEnabled)
        XCTAssertNil(manager.errorMessage)
        XCTAssertEqual(manager.statusMessage, "켜짐 · 다음 로그인부터 실행됩니다.")
    }

    @MainActor
    func testLoginItemNotFoundRegisterFailureKeepsToggleOffAndShowsError() {
        let fake = FakeLoginItemController()
        fake.state = .unavailable
        fake.fail = true
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/Applications/Tokenly.app"))
        manager.setEnabled(true)
        XCTAssertEqual(fake.registerCalls, 1)
        XCTAssertEqual(manager.state, .unavailable)
        XCTAssertFalse(manager.isEnabled)              // the toggle reads isEnabled, so it snaps back to off
        let message = try? XCTUnwrap(manager.errorMessage)
        XCTAssertTrue(message?.contains("등록에 실패했습니다") == true)
        XCTAssertTrue(message?.contains("fake register error") == true)
        XCTAssertEqual(manager.statusMessage, message)
    }

    @MainActor
    func testLoginItemRegisterWithoutErrorButNotConfirmedIsNotShownAsOn() {
        let fake = FakeLoginItemController()
        fake.state = .unavailable
        fake.stateAfterRegister = .unavailable         // call returned, status still .notFound
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/Applications/Tokenly.app"))
        manager.setEnabled(true)
        XCTAssertEqual(fake.registerCalls, 1)
        XCTAssertFalse(manager.isEnabled)
        XCTAssertTrue(manager.errorMessage?.contains("켜짐 상태가 확인되지 않았습니다") == true)
        XCTAssertFalse(manager.statusMessage.hasPrefix("켜짐"))
    }

    @MainActor
    func testLoginItemRequiresApprovalAfterRegister() {
        let fake = FakeLoginItemController()
        fake.state = .unavailable
        fake.stateAfterRegister = .requiresApproval
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/Applications/Tokenly.app"))
        manager.setEnabled(true)
        XCTAssertEqual(manager.state, .requiresApproval)
        XCTAssertNil(manager.errorMessage)
        XCTAssertEqual(manager.statusMessage, "시스템 설정의 로그인 항목에서 승인이 필요합니다.")
    }

    @MainActor
    func testLoginItemUnregisterFailureKeepsOnAndShowsError() {
        let fake = FakeLoginItemController()
        fake.state = .on
        fake.failUnregister = true
        let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: "/Applications/Tokenly.app"))
        manager.setEnabled(false)
        XCTAssertEqual(fake.unregisterCalls, 1)
        XCTAssertTrue(manager.isEnabled)
        XCTAssertTrue(manager.errorMessage?.contains("해제에 실패했습니다") == true)
    }

    @MainActor
    func testLoginItemNotFoundStillBlockedOutsideApplications() {
        let fake = FakeLoginItemController()
        fake.state = .unavailable
        for path in ["/private/tmp/Tokenly.app", NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData/X/Build/Products/Debug/Tokenly.app"] {
            let manager = LoginItemManager(controller: fake, bundleURL: URL(fileURLWithPath: path))
            XCTAssertFalse(manager.canChange, path)
            manager.setEnabled(true)
            XCTAssertNotNil(manager.errorMessage, path)
        }
        XCTAssertEqual(fake.registerCalls, 0)
    }

    func testRemainingLevelsAtBoundaries() {
        XCTAssertEqual(RemainingLevel(percent: 50.1), .healthy)
        XCTAssertEqual(RemainingLevel(percent: 50), .caution)
        XCTAssertEqual(RemainingLevel(percent: 20.1), .caution)
        XCTAssertEqual(RemainingLevel(percent: 20), .low)
    }

    func testMenuBarSummaryUsesRemainingPercentAndMissingMarker() {
        let snapshot = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 71, resetsAt: nil)
        ], fetchedAt: Date())
        XCTAssertEqual(snapshot.menuBarSummary, "5h 29% · 7d —")
        XCTAssertNil(UsageSnapshot(providerName: "Codex", windows: [], fetchedAt: Date()).menuBarSummary)
    }

    func testMenuBarStylesAndFailureStates() {
        let snapshot = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 0, resetsAt: nil),
            UsageWindow(kind: .sevenDays, usedPercent: 100, resetsAt: nil)
        ], fetchedAt: Date())
        XCTAssertEqual(MenuBarPresentation.text(style: .numeric, snapshot: snapshot, isRefreshing: false, hasError: false), "5h 100% · 7d 0%")
        XCTAssertEqual(MenuBarPresentation.text(style: .compact, snapshot: snapshot, isRefreshing: false, hasError: false), "100% · 0%")
        XCTAssertEqual(MenuBarPresentation.text(style: .compact, snapshot: snapshot, isRefreshing: false, hasError: true), "이전 · 100% · 0%")
        XCTAssertEqual(MenuBarPresentation.text(style: .numeric, snapshot: nil, isRefreshing: true, hasError: false), "조회 중")
        XCTAssertEqual(MenuBarPresentation.text(style: .numeric, snapshot: nil, isRefreshing: false, hasError: true), "조회 실패")
        let partial = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .sevenDays, usedPercent: 3, resetsAt: nil)
        ], fetchedAt: Date())
        XCTAssertEqual(MenuBarPresentation.text(style: .numeric, snapshot: partial, isRefreshing: false, hasError: false), "5h — · 7d 97%")
        XCTAssertEqual(MenuBarPresentation.text(style: .compact, snapshot: partial, isRefreshing: false, hasError: false), "— · 97%")
    }

    @MainActor
    func testDisplayStyleAndAppearancePersist() throws {
        let suite = TestDefaults.suite("DisplayPreferences")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.menuBarStyle, .numeric)
        XCTAssertEqual(settings.appearance, .system)
        settings.menuBarStyle = .compact
        settings.appearance = .dark
        let reloaded = ProviderDisplaySettings(defaults: defaults)
        XCTAssertEqual(reloaded.menuBarStyle, .compact)
        XCTAssertEqual(reloaded.appearance, .dark)
        XCTAssertEqual(reloaded.appearance.colorScheme, .dark)
    }

    func testHeartRepresentativePercentUsesLowestValidValueClamped() {
        XCTAssertEqual(HeartGauge.representativePercent([82, 35, 61]), 35)
        XCTAssertEqual(HeartGauge.representativePercent([120, .nan, 90]), 90)
        XCTAssertEqual(HeartGauge.representativePercent([-5, 40]), 0)
        XCTAssertEqual(HeartGauge.representativePercent([100]), 100)
        XCTAssertNil(HeartGauge.representativePercent([]))
        XCTAssertNil(HeartGauge.representativePercent([.nan, .infinity]))
    }

    func testCodexHeartReadingFreshStaleAndHidden() {
        let snapshot = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 18, resetsAt: nil),
            UsageWindow(kind: .sevenDays, usedPercent: 40, resetsAt: nil)
        ], fetchedAt: Date())
        XCTAssertEqual(HeartGauge.codexReading(snapshot: snapshot, hasError: false), .fresh(60))
        XCTAssertEqual(HeartGauge.codexReading(snapshot: snapshot, hasError: true), .stale(60))
        XCTAssertNil(HeartGauge.codexReading(snapshot: nil, hasError: false))
        XCTAssertNil(HeartGauge.codexReading(snapshot: nil, hasError: true))
        XCTAssertNil(HeartGauge.codexReading(snapshot: UsageSnapshot(providerName: "Codex", windows: [], fetchedAt: Date()),
                                             hasError: false))
        let exhausted = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 100, resetsAt: nil)
        ], fetchedAt: Date())
        XCTAssertEqual(HeartGauge.codexReading(snapshot: exhausted, hasError: false), .fresh(0))
    }

    func testExternalHeartReadingHidesUnconnectedAndKeepsStaleHistory() {
        let quotas = [QuotaMetric(name: "3p-weekly", remainingPercent: 100, resetsAt: nil),
                      QuotaMetric(name: "gemini-weekly", remainingPercent: 0, resetsAt: nil)]
        let snapshot = ExternalUsageSnapshot(metrics: .quotas(quotas), fetchedAt: Date())
        XCTAssertEqual(HeartGauge.externalReading(.success(snapshot), lastValidQuotas: quotas), .fresh(0))
        let full = ExternalUsageSnapshot(metrics: .quotas([QuotaMetric(name: "5시간 한도", remainingPercent: 100, resetsAt: nil)]),
                                         fetchedAt: Date())
        XCTAssertEqual(HeartGauge.externalReading(.success(full), lastValidQuotas: nil), .fresh(100))
        // A stale status-line feed with earlier valid data stays visible as grey, not disconnected.
        let history = [QuotaMetric(name: "gemini-weekly", remainingPercent: 42, resetsAt: nil)]
        XCTAssertEqual(HeartGauge.externalReading(.failure(.staleData, previous: nil), lastValidQuotas: history), .stale(42))
        XCTAssertEqual(HeartGauge.externalReading(.failure(.claudeStaleData, previous: nil), lastValidQuotas: history), .stale(42))
        XCTAssertEqual(HeartGauge.externalReading(.failure(.connection, previous: snapshot), lastValidQuotas: quotas), .stale(0))
        // Never received, not connected, or not yet read: hidden.
        XCTAssertNil(HeartGauge.externalReading(.failure(.staleData, previous: nil), lastValidQuotas: nil))
        XCTAssertNil(HeartGauge.externalReading(.failure(.noData, previous: nil), lastValidQuotas: nil))
        XCTAssertNil(HeartGauge.externalReading(.failure(.setupRequired, previous: snapshot), lastValidQuotas: history))
        XCTAssertNil(HeartGauge.externalReading(.idle, lastValidQuotas: history))
        let api = ExternalUsageSnapshot(metrics: .api(day: APITotals(inputTokens: 1, outputTokens: 1, costUSD: 0),
                                                      month: APITotals(inputTokens: 1, outputTokens: 1, costUSD: 0)),
                                        fetchedAt: Date())
        XCTAssertNil(HeartGauge.externalReading(.success(api), lastValidQuotas: nil))
        XCTAssertEqual(HeartGaugeReading.fresh(81.6).percentText, "82%")
        XCTAssertEqual(HeartGaugeReading.stale(0).percentText, "0%")
    }

    func testStoredQuotaRecordIgnoresAgeButRequiresValidValues() throws {
        let old = "2020-01-01T00:00:00Z"
        let agy = Data(#"{"captured_at":"\#(old)","quota":{"gemini-weekly":{"remaining_fraction":0.25},"bad":{"remaining_fraction":3}}}"#.utf8)
        XCTAssertEqual(AGYQuotaParser.storedRecord(agy)?.map(\.remainingPercent), [25])
        XCTAssertThrowsError(try AGYQuotaParser.parse(agy, now: Date()))
        XCTAssertNil(AGYQuotaParser.storedRecord(Data(#"{"captured_at":"\#(old)","quota":{}}"#.utf8)))
        XCTAssertNil(AGYQuotaParser.storedRecord(Data("not json".utf8)))
        let claude = Data(#"{"captured_at":"\#(old)","rate_limits":{"five_hour":{"used_percentage":70,"resets_at":1}}}"#.utf8)
        XCTAssertEqual(ClaudeQuotaParser.storedRecord(claude)?.map(\.remainingPercent), [30])
        XCTAssertNil(ClaudeQuotaParser.storedRecord(Data(#"{"captured_at":"\#(old)","rate_limits":{}}"#.utf8)))
    }

    @MainActor
    func testStaleFeedWithStoredRecordShowsGreyHeartAndMissingFeedHides() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let feed = folder.appendingPathComponent("agy-quota.json")
        try Data(#"{"captured_at":"2020-01-01T00:00:00Z","quota":{"gemini-weekly":{"remaining_fraction":0.4}}}"#.utf8).write(to: feed)
        let suite = TestDefaults.suite("HeartStore")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        settings.showsAGY = true
        let store = ExternalProviderStore(displaySettings: settings,
                                          providers: [.antigravity: AGYStatusLineProvider(fileURL: feed)])
        await store.refresh(.antigravity)?.value
        XCTAssertEqual(HeartGauge.externalReading(store.settledState(for: .antigravity),
                                                  lastValidQuotas: store.lastValidQuotas[.antigravity]), .stale(40))
        let missing = ExternalProviderStore(displaySettings: settings, providers: [
            .antigravity: AGYStatusLineProvider(fileURL: folder.appendingPathComponent("none.json"))])
        await missing.refresh(.antigravity)?.value
        XCTAssertNil(HeartGauge.externalReading(missing.settledState(for: .antigravity),
                                                lastValidQuotas: missing.lastValidQuotas[.antigravity]))
    }

    @MainActor
    func testStylesPersistSwitchAndGaugesFollowVisibilityOrder() throws {
        let suite = TestDefaults.suite("Styles")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        let settings = ProviderDisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.menuBarStyle, .numeric)
        for style in [MenuBarDisplayStyle.compact, .numeric] {
            settings.menuBarStyle = style
            XCTAssertEqual(ProviderDisplaySettings(defaults: defaults).menuBarStyle, style)
        }
        let reloaded = ProviderDisplaySettings(defaults: defaults)
        XCTAssertEqual(HeartGauge.visibleProviders(reloaded), [.codex])
        reloaded.showsAGY = true
        reloaded.showsClaude = true
        XCTAssertEqual(HeartGauge.visibleProviders(reloaded), [.codex, .claude, .antigravity])
        reloaded.showsCodex = false
        XCTAssertEqual(HeartGauge.visibleProviders(reloaded), [.claude, .antigravity])
    }

    @MainActor
    func testSupportedStylesAndRemovedStylesMigrateToNumeric() throws {
        XCTAssertEqual(MenuBarDisplayStyle.allCases, [.numeric, .compact])
        for removed in ["icon", "heart", "bear"] {
            let suite = TestDefaults.suite("Migration.\(removed)")
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { TestDefaults.discard(defaults, suite: suite) }
            defaults.set(removed, forKey: ProviderDisplaySettings.menuBarStyleKey)
            defaults.set(AppAppearance.dark.rawValue, forKey: ProviderDisplaySettings.appearanceKey)
            defaults.set(true, forKey: ProviderDisplaySettings.claudeVisibilityKey)
            defaults.set(false, forKey: ProviderDisplaySettings.codexExpandedKey)
            let settings = ProviderDisplaySettings(defaults: defaults)
            XCTAssertEqual(settings.menuBarStyle, .numeric, "\(removed) → numeric")
            // Written back once; every other saved setting is preserved.
            XCTAssertEqual(defaults.string(forKey: ProviderDisplaySettings.menuBarStyleKey), "numeric")
            XCTAssertEqual(settings.appearance, .dark)
            XCTAssertTrue(settings.showsClaude)
            XCTAssertFalse(settings.codexExpanded)
        }
        // Existing valid choices are kept as they are.
        let suite = TestDefaults.suite("Migration.keep")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        defaults.set(MenuBarDisplayStyle.compact.rawValue, forKey: ProviderDisplaySettings.menuBarStyleKey)
        XCTAssertEqual(ProviderDisplaySettings(defaults: defaults).menuBarStyle, .compact)
        XCTAssertEqual(defaults.string(forKey: ProviderDisplaySettings.menuBarStyleKey), "compact")
    }

    @MainActor
    // MARK: Numeric style (5h large/high, 7d 20% smaller/lower, name below)

    func testNumericItemsMapFiveHourAndSevenDayWithHeartVisibilityRules() {
        let codex = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 60, resetsAt: nil),
            UsageWindow(kind: .sevenDays, usedPercent: 30, resetsAt: nil)
        ], fetchedAt: Date())
        XCTAssertEqual(NumericGauge.codexItem(snapshot: codex, hasError: false),
                       NumericGaugeItem(provider: .codex, primary: 40, secondary: 70, hasSecondarySlot: true, stale: false))
        XCTAssertEqual(NumericGauge.codexItem(snapshot: codex, hasError: true)?.stale, true)
        XCTAssertNil(NumericGauge.codexItem(snapshot: nil, hasError: false))
        let fiveOnly = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 91, resetsAt: nil)],
                                     fetchedAt: Date())
        XCTAssertEqual(NumericGaugeItem.text(NumericGauge.codexItem(snapshot: fiveOnly, hasError: false)?.secondary), "—")

        let claudeQuotas = [QuotaMetric(name: NumericGauge.claudeFiveHour, remainingPercent: 100, resetsAt: nil),
                            QuotaMetric(name: NumericGauge.claudeSevenDay, remainingPercent: 9, resetsAt: nil)]
        let claude = NumericGauge.externalItem(.claude, settled: .success(ExternalUsageSnapshot(metrics: .quotas(claudeQuotas), fetchedAt: Date())),
                                               lastValidQuotas: claudeQuotas)
        XCTAssertEqual(claude, NumericGaugeItem(provider: .claude, primary: 100, secondary: 9, hasSecondarySlot: true, stale: false))
        let staleClaude = NumericGauge.externalItem(.claude, settled: .failure(.claudeStaleData, previous: nil), lastValidQuotas: claudeQuotas)
        XCTAssertEqual(staleClaude?.stale, true)
        XCTAssertEqual(staleClaude?.primary, 100)
        XCTAssertNil(NumericGauge.externalItem(.claude, settled: .failure(.setupRequired, previous: nil), lastValidQuotas: claudeQuotas))
        XCTAssertNil(NumericGauge.externalItem(.antigravity, settled: .idle, lastValidQuotas: nil))

        // AGY buckets are not 5h/7d windows: only the lowest bucket, no second slot.
        let buckets = [QuotaMetric(name: "3p-weekly", remainingPercent: 80, resetsAt: nil),
                       QuotaMetric(name: "gemini-weekly", remainingPercent: 54, resetsAt: nil)]
        let agy = NumericGauge.externalItem(.antigravity, settled: .success(ExternalUsageSnapshot(metrics: .quotas(buckets), fetchedAt: Date())),
                                            lastValidQuotas: buckets)
        XCTAssertEqual(agy, NumericGaugeItem(provider: .antigravity, primary: 54, secondary: nil, hasSecondarySlot: false, stale: false))
        XCTAssertEqual(NumericGaugeItem.text(100), "100")
        XCTAssertEqual(NumericGaugeItem.text(0), "0")
        XCTAssertEqual(NumericGaugeItem.text(nil), "—")
    }

    /// 7d is 20% smaller and 2pt lower than 5h with ≥1pt clear around "/"; lighter weights (5h Semibold,
    /// 7d Medium); every column shares the name baseline; digits never touch the name and nothing
    /// touches the bitmap edge, for 97/89, 28/91, 100/100, 9/100 and 0/0.
    func testNumericLayoutHierarchyAlignmentAndNoOverlap() throws {
        let layout = MenuBarNumericImage.Layout.standard
        XCTAssertEqual(layout.secondaryRatio, 0.8, accuracy: 0.001)
        XCTAssertEqual(layout.drop, 2.0, accuracy: 0.001)
        XCTAssertEqual(layout.separatorGap, 1.2, accuracy: 0.001)
        XCTAssertEqual(layout.columnSpacing, 16, accuracy: 0.001)
        XCTAssertEqual(layout.primaryWeight, .semibold)
        XCTAssertEqual(layout.secondaryWeight, .medium)
        XCTAssertEqual(layout.nameWeight, .semibold)
        func item(_ p: HeartGaugeProvider, _ a: Double?, _ b: Double?) -> NumericGaugeItem {
            NumericGaugeItem(provider: p, primary: a, secondary: b, hasSecondarySlot: p != .antigravity, stale: false)
        }
        let rows = [[item(.codex, 97, 89), item(.claude, 28, 91), item(.antigravity, 9, nil)],
                    [item(.codex, 100, 100), item(.claude, 9, 100), item(.antigravity, 100, nil)],
                    [item(.codex, 0, 0), item(.claude, 40, 70)]]
        for items in rows {
            var nameBaselines: Set<CGFloat> = []
            for it in items {
                let column = MenuBarNumericImage.column(it, layout: layout, color: .black)
                let digits = column.runs.dropLast(), name = try XCTUnwrap(column.runs.last)
                nameBaselines.insert(name.baseline)
                let lowestDigit = digits.map { $0.baseline - MenuBarNumericImage.ink($0.line).minY }.max() ?? 0
                let nameTop = name.baseline - MenuBarNumericImage.ink(name.line).maxY
                let nameBottom = name.baseline - MenuBarNumericImage.ink(name.line).minY
                let topDigit = digits.map { $0.baseline - MenuBarNumericImage.ink($0.line).maxY }.min() ?? 0
                XCTAssertGreaterThanOrEqual(nameTop - lowestDigit, 1.5, "\(it.name) digits too close to the name")
                XCTAssertGreaterThan(topDigit, 1, "\(it.name) top clipped")
                XCTAssertLessThan(nameBottom, 21, "\(it.name) bottom clipped")
                if it.hasSecondarySlot {
                    let primary = try XCTUnwrap(digits.first), secondary = try XCTUnwrap(digits.last)
                    XCTAssertEqual(secondary.baseline - primary.baseline, 2.0, accuracy: 0.01)
                    // Visual space between 5h ink, "/" ink and 7d ink, from actual glyph positions.
                    let boxes = digits.map { r -> CGRect in
                        let i = MenuBarNumericImage.ink(r.line)
                        return CGRect(x: r.x + i.minX, y: r.baseline - i.maxY, width: i.width, height: i.height)
                    }
                    for (left, right) in zip(boxes, boxes.dropFirst()) {
                        XCTAssertEqual(right.minX - left.maxX, 1.2, accuracy: 0.01, "\(it.name) gap around the slash")
                    }
                    let pSize = CTFontGetSize(try XCTUnwrap(fontOf(primary.line)))
                    let sSize = CTFontGetSize(try XCTUnwrap(fontOf(secondary.line)))
                    XCTAssertEqual(sSize / pSize, 0.8, accuracy: 0.01)
                }
            }
            XCTAssertEqual(nameBaselines.count, 1, "names must share one baseline across columns")
            for dark in [false, true] {
                let image = try XCTUnwrap(MenuBarNumericImage.render(items, dark: dark, scale: 2))
                XCTAssertEqual(image.height, 44)
                let px = rgba(image), w = image.width, h = image.height
                func a(_ x: Int, _ y: Int) -> UInt8 { px[(y * w + x) * 4 + 3] }
                XCTAssertEqual((0..<w).map { max(a($0, 0), a($0, h - 1)) }.max(), 0)
                XCTAssertEqual((0..<h).map { max(a(0, $0), a(w - 1, $0)) }.max(), 0)
            }
            XCTAssertEqual(MenuBarNumericImage.size(items).height, 22)
        }
    }

    private func fontOf(_ line: CTLine) -> CTFont? {
        guard let run = (CTLineGetGlyphRuns(line) as? [CTRun])?.first else { return nil }
        let attributes = CTRunGetAttributes(run) as NSDictionary
        return attributes[kCTFontAttributeName as String].map { $0 as! CTFont }
    }

    // MARK: Codex rate-limit reset credits (official account/rateLimits/read, read-only)

    private func codexResponse(_ resetCredits: String) -> Data {
        Data("""
        {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300,"resetsAt":1792710000},
        "secondary":{"usedPercent":10,"windowDurationMins":10080,"resetsAt":1793000000}}\(resetCredits)}}
        """.utf8)
    }

    func testResetCreditsParseCountAndExpiries() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        let data = codexResponse(#","rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"a","grantedAt":1792000000,"expiresAt":1793900000,"status":"available","resetType":"codexRateLimits","title":"T"},{"id":"b","grantedAt":1792000000,"expiresAt":1793270000,"status":"available","resetType":"codexRateLimits","title":null}]}"#)
        let snapshot = try CodexRateLimitParser.parse(data, fetchedAt: now)
        XCTAssertEqual(snapshot.windows.count, 2)
        let credits = try XCTUnwrap(snapshot.resetCredits)
        XCTAssertEqual(credits.availableCount, 2)
        XCTAssertEqual(credits.usableCount(now: now), 2)
        // Soonest expiry first.
        XCTAssertEqual(credits.usableCredits(now: now).map(\.expiresAt), [Date(timeIntervalSince1970: 1_793_270_000),
                                                                         Date(timeIntervalSince1970: 1_793_900_000)])
        XCTAssertEqual(ResetCreditText.countText(credits, now: now), "2회 사용 가능")
        let seoul = try XCTUnwrap(TimeZone(identifier: "Asia/Seoul"))
        XCTAssertEqual(ResetCreditText.detailLines(credits, now: now, timeZone: seoul),
                       ["1회차 사용 기한: 10월 29일 오후 7:33", "2회차 사용 기한: 11월 6일 오전 2:33"])
        // A deadline in another year shows the year.
        XCTAssertEqual(ResetCreditText.deadline(Date(timeIntervalSince1970: 1_799_000_000), now: now, timeZone: seoul),
                       "2027년 1월 4일 오전 3:13")
    }

    func testExpiredAndNonAvailableResetCreditsAreNotCounted() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        let data = codexResponse(#","rateLimitResetCredits":{"availableCount":3,"credits":[{"id":"a","grantedAt":1,"expiresAt":1792600000,"status":"available","resetType":"codexRateLimits"},{"id":"b","grantedAt":1,"expiresAt":null,"status":"available","resetType":"codexRateLimits"},{"id":"c","grantedAt":1,"expiresAt":1799000000,"status":"redeeming","resetType":"codexRateLimits"},{"id":"d","grantedAt":1,"expiresAt":1799000000,"status":"available","resetType":"unknown"}]}"#)
        let credits = try XCTUnwrap(try CodexRateLimitParser.parse(data, fetchedAt: now).resetCredits)
        // 3 reported − 1 listed as available but already expired; "redeeming" and non-Codex rows are not usable.
        XCTAssertEqual(credits.usableCount(now: now), 2)
        XCTAssertEqual(credits.usableCredits(now: now).count, 1)
        let lines = ResetCreditText.detailLines(credits, now: now)
        // Expired and non-available rows are not listed; the capped list is flagged instead of looking complete.
        XCTAssertEqual(lines, ["1회차 사용 기한 없음", "나머지 1회는 사용 기한 정보가 제공되지 않았습니다."])
    }

    func testZeroCountOnlyAndMissingResetCredits() throws {
        let now = Date(timeIntervalSince1970: 1_792_700_000)
        let zero = try XCTUnwrap(try CodexRateLimitParser.parse(
            codexResponse(#","rateLimitResetCredits":{"availableCount":0,"credits":[]}"#), fetchedAt: now).resetCredits)
        XCTAssertEqual(zero.usableCount(now: now), 0)
        XCTAssertEqual(ResetCreditText.countText(zero, now: now), "사용 가능 없음")
        XCTAssertEqual(ResetCreditText.detailLines(zero, now: now), [])
        // Count only: details null.
        let countOnly = try XCTUnwrap(try CodexRateLimitParser.parse(
            codexResponse(#","rateLimitResetCredits":{"availableCount":2,"credits":null}"#), fetchedAt: now).resetCredits)
        XCTAssertNil(countOnly.credits)
        XCTAssertEqual(ResetCreditText.countText(countOnly, now: now), "2회 사용 가능")
        XCTAssertEqual(ResetCreditText.detailLines(countOnly, now: now), ["사용 기한 정보는 제공되지 않았습니다."])
        // Field absent or null: no made-up values, just a notice.
        for extra in ["", #","rateLimitResetCredits":null"#] {
            let snapshot = try CodexRateLimitParser.parse(codexResponse(extra), fetchedAt: now)
            XCTAssertNil(snapshot.resetCredits)
            XCTAssertEqual(snapshot.windows.count, 2)
            XCTAssertEqual(ResetCreditText.detailLines(nil, now: now), ["Codex가 재설정 권한 정보를 제공하지 않았습니다."])
        }
    }

    private func rgba(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    @MainActor
    func testInvalidDisplayPreferencesUseSafeDefaults() throws {
        let suite = TestDefaults.suite("InvalidPreferences")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestDefaults.discard(defaults, suite: suite) }
        defaults.set("unknown-style", forKey: ProviderDisplaySettings.menuBarStyleKey)
        defaults.set("unknown-appearance", forKey: ProviderDisplaySettings.appearanceKey)
        let settings = ProviderDisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.menuBarStyle, .numeric)
        XCTAssertEqual(settings.appearance, .system)
    }

    func testAGYNewStatusLineReceiptRecoversFromStaleFeed() throws {
        let received = Date(timeIntervalSince1970: 1_792_700_000)
        func payload(at date: Date) -> Data {
            let stamp = ISO8601DateFormatter().string(from: date)
            return Data(#"{"captured_at":"\#(stamp)","quota":{"gemini-weekly":{"remaining_fraction":0,"reset_time":null}}}"#.utf8)
        }
        let later = received.addingTimeInterval(901)
        XCTAssertThrowsError(try AGYQuotaParser.parse(payload(at: received), now: later)) {
            XCTAssertEqual($0 as? ExternalProviderError, .staleData)
        }
        let fresh = try AGYQuotaParser.parse(payload(at: later), now: later)
        guard case .quotas(let quotas) = fresh.metrics else { return XCTFail("Expected quota") }
        XCTAssertEqual(quotas.first?.remainingPercent, 0)
        XCTAssertEqual(fresh.fetchedAt, later)
    }

    func testCompactDateAcrossDayAndYearBoundary() {
        let zone = TimeZone(identifier: "Asia/Seoul")!
        let locale = Locale(identifier: "ko_KR")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 23))!
        let tomorrow = calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 9))!
        let later = calendar.date(from: DateComponents(year: 2027, month: 1, day: 3, hour: 9))!
        XCTAssertTrue(CompactDateTime.string(for: tomorrow, now: now, locale: locale, timeZone: zone).contains("내일"))
        XCTAssertTrue(CompactDateTime.string(for: later, now: now, locale: locale, timeZone: zone).contains("2027"))
        XCTAssertEqual(CompactDateTime.lastRefreshText(for: tomorrow, now: now, locale: locale, timeZone: zone),
                       "마지막 갱신 시간 \(CompactDateTime.string(for: tomorrow, now: now, locale: locale, timeZone: zone))")
    }

    @MainActor
    func testDecodedResponseProducesBothMenuBarValues() async throws {
        let data = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":79,"windowDurationMins":300,"resetsAt":null},"secondary":{"usedPercent":84,"windowDurationMins":10080,"resetsAt":null}}}}"#.utf8)
        let snapshot = try CodexRateLimitParser.parse(data)
        let store = UsageStore(provider: SequenceProvider(responses: [.success(snapshot)]))
        if let task = store.refresh() { await task.value }
        XCTAssertEqual(store.menuBarText, "5h 21% · 7d 16%")
    }

    @MainActor
    func testRefreshSuccessThenFailureMarksPreviousData() async {
        let snapshot = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 71, resetsAt: nil),
            UsageWindow(kind: .sevenDays, usedPercent: 83, resetsAt: nil)
        ], fetchedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let provider = SequenceProvider(responses: [.success(snapshot), .failure(.connection)])
        let store = UsageStore(provider: provider)
        if let task = store.refresh() { await task.value }
        XCTAssertEqual(store.menuBarText, "5h 29% · 7d 17%")
        XCTAssertNil(store.errorMessage)
        if let task = store.refresh() { await task.value }
        XCTAssertEqual(store.menuBarText, "이전 · 5h 29% · 7d 17%")
        XCTAssertEqual(store.snapshot?.fetchedAt, snapshot.fetchedAt)
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testExpiredLoginTitlesCodexSectionUntilASuccess() async {
        let snapshot = UsageSnapshot(providerName: "Codex", windows: [
            UsageWindow(kind: .fiveHours, usedPercent: 10, resetsAt: nil)
        ], fetchedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let expired = UsageProviderError.requestFailed(CodexRequestError(code: -32603, reason: "401 token_revoked"))
        let provider = SequenceProvider(responses: [.failure(expired), .success(snapshot), .failure(expired),
                                                    .failure(.connection), .success(snapshot)])
        let store = UsageStore(provider: provider)
        var titles: [String?] = []
        for _ in 0..<5 {
            if let task = store.refresh() { await task.value }
            titles.append(store.statusText)
        }
        XCTAssertEqual(titles, ["로그인 필요", nil, "로그인 필요 · 이전 데이터", "조회 실패 · 이전 데이터", nil])
        XCTAssertFalse(store.needsLogin)
    }

    @MainActor
    func testRefreshFailureWithoutPreviousDataShowsNoNumber() async {
        let store = UsageStore(provider: SequenceProvider(responses: [.failure(.cliUnavailable)]))
        if let task = store.refresh() { await task.value }
        XCTAssertEqual(store.menuBarText, "조회 실패")
        XCTAssertNil(store.snapshot)
        XCTAssertTrue(store.errorMessage?.contains("CLI") == true)
    }

    @MainActor
    func testPopoverAttentionRefreshesAtSixtySecondsButNotBefore() async {
        let clock = UsageClock(Date(timeIntervalSince1970: 1_700_000_000))
        let first = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 97, resetsAt: nil)], fetchedAt: clock.date)
        let second = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 99, resetsAt: nil)], fetchedAt: clock.date.addingTimeInterval(60))
        let provider = SequenceProvider(responses: [.success(first), .success(second)])
        let store = UsageStore(provider: provider, now: { clock.date })
        if let task = store.refresh() { await task.value }
        clock.date.addTimeInterval(59)
        XCTAssertNil(store.refreshIfStale())
        let freshCount = await provider.fetchCount
        XCTAssertEqual(freshCount, 1)
        clock.date.addTimeInterval(1)
        if let task = store.refreshIfStale() { await task.value } else { XCTFail("Expected refresh at 60 seconds") }
        let staleCount = await provider.fetchCount
        XCTAssertEqual(staleCount, 2)
        XCTAssertEqual(store.menuBarText, "5h 1% · 7d —")
    }

    @MainActor
    func testAttentionSkipsInFlightAndRepeatedFailureButManualBypassesCooldown() async {
        let clock = UsageClock(Date(timeIntervalSince1970: 1_700_000_000))
        let first = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 97, resetsAt: nil)], fetchedAt: clock.date)
        let provider = SequenceProvider(responses: [.success(first), .failure(.connection), .success(first)])
        let store = UsageStore(provider: provider, now: { clock.date })
        let firstTask = store.refresh()
        XCTAssertNil(store.refreshIfStale(), "An in-flight CLI request must not be duplicated")
        await firstTask?.value
        clock.date.addTimeInterval(60)
        if let task = store.refreshIfStale() { await task.value } else { XCTFail("Expected stale refresh") }
        XCTAssertEqual(store.snapshot?.fetchedAt, first.fetchedAt)
        XCTAssertEqual(store.menuBarText, "이전 · 5h 3% · 7d —")
        clock.date.addTimeInterval(1)
        XCTAssertNil(store.refreshIfStale(), "Repeated popover opens after failure must not spawn more CLI processes")
        let afterFailureCount = await provider.fetchCount
        XCTAssertEqual(afterFailureCount, 2)
        if let task = store.refresh() { await task.value } else { XCTFail("Manual refresh should remain immediate") }
        let afterManualCount = await provider.fetchCount
        XCTAssertEqual(afterManualCount, 3)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testWakeNotificationRefreshesOnlyStaleCodexData() async throws {
        let clock = UsageClock(Date(timeIntervalSince1970: 1_700_000_000))
        let first = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 97, resetsAt: nil)], fetchedAt: clock.date)
        let second = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 99, resetsAt: nil)], fetchedAt: clock.date.addingTimeInterval(60))
        let provider = SequenceProvider(responses: [.success(first), .success(second)])
        let notifications = NotificationCenter()
        let store = UsageStore(provider: provider, now: { clock.date }, wakeNotifications: notifications, wakeDelay: 0.05)
        store.start()
        for _ in 0..<100 {
            if await provider.fetchCount > 0 { break }
            await Task.yield()
        }
        clock.date.addTimeInterval(59)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        let beforeWakeCount = await provider.fetchCount
        XCTAssertEqual(beforeWakeCount, 1, "Data under a minute old is not refreshed on wake")
        clock.date.addTimeInterval(1)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        for _ in 0..<100 { await Task.yield() }
        let rightAfterWakeCount = await provider.fetchCount
        XCTAssertEqual(rightAfterWakeCount, 1, "The wake refresh waits for the network")
        try await Task.sleep(nanoseconds: 300_000_000)
        let afterWakeCount = await provider.fetchCount
        XCTAssertEqual(afterWakeCount, 2)
        XCTAssertEqual(store.snapshot?.fetchedAt, second.fetchedAt)
        notifications.post(name: NSWorkspace.willSleepNotification, object: nil)
    }

    @MainActor
    func testCodexTimerRestsWhileAsleepAndWakeRefreshesOnce() async throws {
        let clock = UsageClock(Date(timeIntervalSince1970: 1_700_000_000))
        let snapshot = UsageSnapshot(providerName: "Codex", windows: [UsageWindow(kind: .fiveHours, usedPercent: 40, resetsAt: nil)], fetchedAt: clock.date)
        let provider = SequenceProvider(responses: [.success(snapshot), .success(snapshot)])
        let store = UsageStore(provider: provider, now: { clock.date }, wakeNotifications: NotificationCenter(), wakeDelay: 0.05)
        if let task = store.refresh() { await task.value }
        clock.date.addTimeInterval(600)
        store.handleSystemWillSleep()
        XCTAssertNil(store.refreshOnTimer(), "A dark wake tick must not start the Codex CLI")
        // Dark wake followed by sleep cancels the pending wake refresh.
        store.handleSystemDidWake()
        store.handleSystemWillSleep()
        try await Task.sleep(nanoseconds: 200_000_000)
        var count = await provider.fetchCount
        XCTAssertEqual(count, 1)
        store.handleSystemDidWake()
        store.handleSystemDidWake()
        XCTAssertFalse(store.isSystemAsleep)
        XCTAssertNil(store.refreshOnTimer(), "An overdue tick right after wake still waits for the network")
        try await Task.sleep(nanoseconds: 300_000_000)
        count = await provider.fetchCount
        XCTAssertEqual(count, 2, "Repeated wake notifications collapse into one refresh")
        XCTAssertNil(store.errorMessage)
        store.handleSystemWillSleep()
    }

    @MainActor
    func testOneMinuteTimerBacksOffFailuresAndManualBypassesIt() async {
        let clock = UsageClock(Date(timeIntervalSince1970: 1_700_000_000))
        let provider = SequenceProvider(responses: [.failure(.connection), .failure(.connection), .failure(.connection)])
        let store = UsageStore(provider: provider, now: { clock.date })
        if let task = store.refresh() { await task.value }
        XCTAssertNil(store.refreshIfStale(), "No success must still respect the recent attempt cooldown")
        clock.date.addTimeInterval(59)
        XCTAssertNil(store.refreshOnTimer(), "A timer tick near an attention attempt must not duplicate the CLI call")
        clock.date.addTimeInterval(1)
        XCTAssertNil(store.refreshOnTimer(), "A failed automatic request waits five minutes")
        clock.date.addTimeInterval(239)
        XCTAssertNil(store.refreshOnTimer())
        clock.date.addTimeInterval(1)
        if let task = store.refreshOnTimer() { await task.value } else { XCTFail("Periodic refresh must still run") }
        XCTAssertNil(store.refreshOnTimer(), "A second tick in the same minute must be skipped")
        let periodicCount = await provider.fetchCount
        XCTAssertEqual(periodicCount, 2)
        if let task = store.refresh() { await task.value } else { XCTFail("Manual refresh should bypass cooldown") }
        let manualCount = await provider.fetchCount
        XCTAssertEqual(manualCount, 3)
        XCTAssertEqual(UsageStore.automaticRefreshInterval, 60)
        XCTAssertEqual(UsageStore.failedAutomaticRetryInterval, 300)
    }

    @MainActor
    func testTimerDoesNotRepeatRecentPopoverSuccess() async {
        let clock = UsageClock(Date(timeIntervalSince1970: 1_700_000_000))
        let first = UsageSnapshot(providerName: "Codex", windows: [], fetchedAt: clock.date)
        let second = UsageSnapshot(providerName: "Codex", windows: [], fetchedAt: clock.date.addingTimeInterval(60))
        let third = UsageSnapshot(providerName: "Codex", windows: [], fetchedAt: clock.date.addingTimeInterval(120))
        let provider = SequenceProvider(responses: [.success(first), .success(second), .success(third)])
        let store = UsageStore(provider: provider, now: { clock.date })
        if let task = store.refresh() { await task.value }
        clock.date.addTimeInterval(60)
        if let task = store.refreshIfStale() { await task.value } else { XCTFail("Expected popover refresh") }
        clock.date.addTimeInterval(1)
        XCTAssertNil(store.refreshOnTimer())
        let afterPopover = await provider.fetchCount
        XCTAssertEqual(afterPopover, 2)
        clock.date.addTimeInterval(59)
        if let task = store.refreshOnTimer() { await task.value } else { XCTFail("Expected next periodic refresh") }
        let afterTimer = await provider.fetchCount
        XCTAssertEqual(afterTimer, 3)
    }

}

private final class FakeLoginItemController: LoginItemControlling {
    var state: LoginItemState = .off
    var registerCalls = 0
    var unregisterCalls = 0
    var fail = false
    var failUnregister = false
    /// What `status` reports after a register call that did not throw (the system may still say otherwise).
    var stateAfterRegister: LoginItemState = .on

    func register() throws {
        registerCalls += 1
        if fail { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "fake register error"]) }
        state = stateAfterRegister
    }

    func unregister() throws {
        unregisterCalls += 1
        if failUnregister { throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "fake unregister error"]) }
        state = .off
    }
}

private struct StubAdminKeyStore: AdminKeyStoring {
    let key: String?
    func read() -> String? { key }
    func save(_ key: String) -> Bool { false }
    func delete() -> Bool { false }
}

private actor SequenceProvider: UsageProvider {
    let name = "Codex"
    private var responses: [Result<UsageSnapshot, UsageProviderError>]
    private(set) var fetchCount = 0

    init(responses: [Result<UsageSnapshot, UsageProviderError>]) {
        self.responses = responses
    }

    func fetch() async throws -> UsageSnapshot {
        fetchCount += 1
        return try responses.removeFirst().get()
    }
}

@MainActor
private final class UsageClock {
    var date: Date
    init(_ date: Date) { self.date = date }
}

private actor CountingExternalProvider: ExternalUsageProvider {
    let id: ExternalProviderID = .antigravity
    private(set) var fetchCount = 0

    func fetch() async throws -> ExternalUsageSnapshot {
        fetchCount += 1
        return ExternalUsageSnapshot(
            metrics: .quotas([QuotaMetric(name: "gemini-weekly", remainingPercent: 50, resetsAt: nil)]),
            fetchedAt: Date()
        )
    }
}

/// Test-only preference suites, for every test that needs its own UserDefaults. A plain suite name lands in
/// ~/Library/Preferences, and even after `removePersistentDomain` cfprefsd later writes an empty `<suite>.plist`
/// there, so every run used to leave one file per suite (1,082 had piled up by Stage 6-9B). An absolute-path suite
/// keeps the file in a temporary folder instead; each name is unique, so parallel tests never share a suite.
enum TestDefaults {
    /// Files a crashed or killed run could not discard are swept on the next run once they are this old, so a
    /// suite still in use by a concurrent run is never touched.
    static let staleAge: TimeInterval = 3_600

    static let folder: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenlyTests-Preferences", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        sweepStale(in: url)
        return url
    }()

    static func suite(_ name: String) -> String {
        folder.appendingPathComponent("TokenlyTests.\(name).\(UUID().uuidString)").path
    }

    /// Only a suite made by `suite(_:)`: never the app's own domain, `standard`, or a plain name.
    static func isTestSuite(_ suite: String) -> Bool {
        suite.hasPrefix(folder.path + "/TokenlyTests.") && !suite.contains("/../")
    }

    static func discard(_ defaults: UserDefaults, suite: String) {
        guard isTestSuite(suite) else {
            assertionFailure("Refusing to clear a non-test preference domain: \(suite)")
            return
        }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(atPath: suite + ".plist")
    }

    private static func sweepStale(in folder: URL) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix("TokenlyTests.") && name.hasSuffix(".plist") {
            let path = folder.appendingPathComponent(name).path
            guard let modified = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) > staleAge else { continue }
            try? manager.removeItem(atPath: path)
        }
    }
}

// MARK: - v0.4.1 AI warning design B (cream caution, pearl low with sparkles)

extension TokenlyTests {
    private func contrast(_ a: AuroraPalette.RGB, _ b: AuroraPalette.RGB) -> Double {
        func luminance(_ c: AuroraPalette.RGB) -> Double {
            func channel(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
        }
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    func testAIWarningPaletteIsSeparateAndThresholdsUnchanged() {
        XCTAssertEqual(RemainingLevel(percent: 50.1), .healthy)
        XCTAssertEqual(RemainingLevel(percent: 50), .caution)
        XCTAssertEqual(RemainingLevel(percent: 20.1), .caution)
        XCTAssertEqual(RemainingLevel(percent: 20), .low)
        XCTAssertEqual(AIWarningPalette.cream(dark: true), HarmonyPalette.hex(0xFFF0C4))
        XCTAssertEqual(AIWarningPalette.cream(dark: false), HarmonyPalette.hex(0xF6E2A6))
        XCTAssertEqual(AIWarningPalette.pearl.first, HarmonyPalette.hex(0xFFFFFF))
        // RAM's amber (shared with the system monitor) is not reused or changed.
        XCTAssertEqual(HarmonyPalette.amber(dark: true), HarmonyPalette.hex(0xF4D39A))
        XCTAssertNotEqual(AIWarningPalette.cream(dark: true), HarmonyPalette.amber(dark: true))
        // Light mode: cream and pearl get a visible edge; dark mode and healthy bars do not.
        for level in [RemainingLevel.caution, .low] {
            XCTAssertNotEqual(AIWarningPalette.edge(level, dark: false), .clear)
            XCTAssertEqual(AIWarningPalette.edge(level, dark: true), .clear)
        }
        XCTAssertEqual(AIWarningPalette.edge(.healthy, dark: false), .clear)
        // The star and "부족" ink reads on the light popover (#ECECEE) and on the dark one (#2A2A2D).
        XCTAssertGreaterThanOrEqual(contrast(AIWarningPalette.pearlInk(dark: false), HarmonyPalette.hex(0xECECEE)), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(AIWarningPalette.pearlInk(dark: true), HarmonyPalette.hex(0x2A2A2D)), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(AIWarningPalette.spark(dark: false), HarmonyPalette.hex(0xE0E0E2)), 3)
        // Sparkles are off unless the popover reports itself on screen.
        XCTAssertFalse(EnvironmentValues().remainingSparkleActive)
        XCTAssertEqual(PearlSparkles.stars.count, 3)
    }

    func testLowRemainingIsAnnouncedWithStarAndText() {
        XCTAssertEqual(RemainingLevelCopy.displayText(12), "✦ 12% 남음 · 부족")
        XCTAssertEqual(RemainingLevelCopy.displayText(20), "✦ 20% 남음 · 부족")
        XCTAssertEqual(RemainingLevelCopy.displayText(21), "21% 남음")
        XCTAssertEqual(RemainingLevelCopy.displayText(38), "38% 남음")
        XCTAssertEqual(RemainingLevelCopy.spoken(8), "8% 남음, 한도 부족")
        XCTAssertEqual(RemainingLevelCopy.accessibilityValue(12.34, decimals: 1), "12.3퍼센트, 한도 부족")
        XCTAssertEqual(RemainingLevelCopy.accessibilityValue(72), "72퍼센트")
        let low = NumericGaugeItem(provider: .claude, primary: 12, secondary: 41, hasSecondarySlot: true, stale: false)
        XCTAssertTrue(low.isLow)
        XCTAssertTrue(low.accessibilityText.hasSuffix(", 한도 부족"))
        let sevenDayLow = NumericGaugeItem(provider: .codex, primary: 80, secondary: 20, hasSecondarySlot: true, stale: false)
        XCTAssertTrue(sevenDayLow.isLow)
        let fine = NumericGaugeItem(provider: .antigravity, primary: 21, secondary: nil, hasSecondarySlot: false, stale: false)
        XCTAssertFalse(fine.isLow)
        XCTAssertFalse(fine.accessibilityText.contains("부족"))
    }

    /// The menu bar star sits left of the digits with clear space, inside the 22 pt row, and a column without a
    /// low value has no star.
    func testMenuBarLowStarNeverOverlapsDigitsOrName() throws {
        let layout = MenuBarNumericImage.Layout.standard
        let cases = [NumericGaugeItem(provider: .codex, primary: 12, secondary: 41, hasSecondarySlot: true, stale: false),
                     NumericGaugeItem(provider: .claude, primary: 100, secondary: 9, hasSecondarySlot: true, stale: true),
                     NumericGaugeItem(provider: .antigravity, primary: 8, secondary: nil, hasSecondarySlot: false, stale: false),
                     NumericGaugeItem(provider: .codex, primary: 0, secondary: 0, hasSecondarySlot: true, stale: false)]
        for item in cases {
            let column = MenuBarNumericImage.column(item, layout: layout, color: .black)
            let star = try XCTUnwrap(column.star, "\(item.name) should show the low star")
            XCTAssertEqual(star.width, MenuBarNumericImage.starSize)
            let digits = column.runs.dropLast(), name = try XCTUnwrap(column.runs.last)
            let digitBoxes = digits.map { r -> CGRect in
                let i = MenuBarNumericImage.ink(r.line)
                return CGRect(x: r.x + i.minX, y: r.baseline - i.maxY, width: i.width, height: i.height)
            }
            let firstDigit = try XCTUnwrap(digitBoxes.map(\.minX).min())
            XCTAssertEqual(firstDigit - star.maxX, MenuBarNumericImage.starGap, accuracy: 0.01, "\(item.name) star gap")
            for box in digitBoxes { XCTAssertFalse(box.intersects(star), "\(item.name) star overlaps digits") }
            let nameInk = MenuBarNumericImage.ink(name.line)
            let nameTop = name.baseline - nameInk.maxY
            XCTAssertLessThan(star.maxY, nameTop, "\(item.name) star reaches the name")
            XCTAssertGreaterThanOrEqual(star.minX, 0)
            XCTAssertLessThanOrEqual(star.maxX, column.width)
            XCTAssertGreaterThan(star.minY, 1)
            XCTAssertLessThan(star.maxY, MenuBarNumericImage.height - 1)
        }
        let plain = NumericGaugeItem(provider: .claude, primary: 43, secondary: 38, hasSecondarySlot: true, stale: false)
        let plainColumn = MenuBarNumericImage.column(plain, layout: layout, color: .black)
        XCTAssertNil(plainColumn.star)
        // The star is drawn: ink appears left of the digits, and the 22 pt height is kept.
        for dark in [false, true] {
            let image = try XCTUnwrap(MenuBarNumericImage.render([cases[0]], dark: dark, scale: 2))
            XCTAssertEqual(image.height, 44)
            let px = rgba(image), w = image.width
            let star = try XCTUnwrap(MenuBarNumericImage.column(cases[0], layout: layout, color: .black).star)
            let cx = Int((MenuBarNumericImage.sidePadding + star.midX) * 2), cy = Int(star.midY * 2)
            XCTAssertGreaterThan(px[(cy * w + cx) * 4 + 3], 128, "star centre is inked (dark=\(dark))")
        }
    }
}

// MARK: - v0.4.1 sparkle as Core Animation layers (same sequence, no per-frame app work)

extension TokenlyTests {
    func testSparkleTimelineKeepsTheApprovedSequence() {
        XCTAssertEqual(PearlSparkleTimeline.sweep, 1.4)
        let stars = (0..<3).map(PearlSparkleTimeline.star)
        for (star, on) in zip(stars, [0.3, 1.5, 2.7]) { XCTAssertEqual(star.on, on, accuracy: 1e-9) }
        for star in stars {
            XCTAssertEqual(star.peak - star.on, 0.45, accuracy: 1e-9)
            XCTAssertEqual(star.off - star.peak, 0.6, accuracy: 1e-9)
        }
        XCTAssertEqual(PearlSparkleTimeline.cycle, 6.35, accuracy: 1e-9, "3.15 s of motion, 3.2 s still")
        XCTAssertLessThan(stars[2].off, PearlSparkleTimeline.cycle)
    }

    @MainActor
    func testSparkleLayersAnimateOnlyWhenAskedAndRestStill() throws {
        let view = SparkleLayerView(frame: CGRect(x: 0, y: 0, width: 300, height: 20))
        let size = CGSize(width: 300, height: 20)
        view.configure(fillWidth: 36, trackHeight: 8, dark: true, animates: false, size: size)
        XCTAssertFalse(view.isAnimating)
        XCTAssertTrue(view.sheenClip.isHidden)
        XCTAssertEqual(view.stars.map(\.opacity), [0.85, 0.85, 0.85])
        XCTAssertNil(view.stars[0].animation(forKey: "twinkle"))

        view.configure(fillWidth: 36, trackHeight: 8, dark: true, animates: true, size: size)
        XCTAssertTrue(view.isAnimating)
        XCTAssertFalse(view.sheenClip.isHidden)
        let sweep = try XCTUnwrap(view.sheen.animation(forKey: "sweep") as? CAKeyframeAnimation)
        XCTAssertEqual(sweep.duration, PearlSparkleTimeline.cycle, accuracy: 1e-9)
        XCTAssertEqual(sweep.repeatCount, .infinity)
        XCTAssertEqual(sweep.keyTimes?[1].doubleValue ?? 0, 1.4 / 6.35, accuracy: 1e-9)
        for (index, layer) in view.stars.enumerated() {
            let group = try XCTUnwrap(layer.animation(forKey: "twinkle") as? CAAnimationGroup)
            XCTAssertEqual(group.duration, PearlSparkleTimeline.cycle, accuracy: 1e-9)
            let fade = try XCTUnwrap(group.animations?.first as? CAKeyframeAnimation)
            XCTAssertEqual(fade.keyPath, "opacity")
            XCTAssertEqual(fade.values?.compactMap { ($0 as? NSNumber)?.doubleValue }, [0, 0, 1, 0, 0])
            XCTAssertEqual(fade.keyTimes?[1].doubleValue ?? 0, PearlSparkleTimeline.star(index).on / 6.35, accuracy: 1e-9)
        }
        // Repeated updates while animating (SwiftUI re-renders) do not restart the animation.
        let started = view.sheen.animation(forKey: "sweep")?.beginTime
        view.configure(fillWidth: 36, trackHeight: 8, dark: true, animates: true, size: size)
        XCTAssertEqual(view.sheen.animation(forKey: "sweep")?.beginTime, started)

        // Closing the popover or turning on Reduce Motion stops everything and shows still stars.
        view.configure(fillWidth: 36, trackHeight: 8, dark: true, animates: false, size: size)
        XCTAssertFalse(view.isAnimating)
        XCTAssertNil(view.sheen.animation(forKey: "sweep"))
        XCTAssertTrue(view.stars.allSatisfy { $0.animation(forKey: "twinkle") == nil && $0.opacity == 0.85 })
        // An empty fill has nothing to animate.
        view.configure(fillWidth: 0, trackHeight: 8, dark: true, animates: true, size: size)
        XCTAssertFalse(view.isAnimating)
    }

    func testSheenGradientEndsAreTransparentBandColoursNotBlack() throws {
        for dark in [true, false] {
            let colors = SparkleLayerView.sheenColors(dark: dark)
            XCTAssertEqual(colors.count, 4)
            XCTAssertEqual(colors.first?.alpha, 0)
            XCTAssertEqual(colors.last?.alpha, 0)
            let first = try XCTUnwrap(colors.first?.components), band = try XCTUnwrap(colors[1].components)
            XCTAssertEqual(Array(first.prefix(3)), Array(band.prefix(3)), "same RGB as the first band, not black")
        }
    }
}
