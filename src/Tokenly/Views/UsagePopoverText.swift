import AppKit
import SwiftUI

enum UsagePopoverCopy {
    static var claudeIdleDetail: String {
#if !TOKENLY_CLAUDE_DEV
        return "Claude SDK 자동 조회를 기다립니다. 실행 환경이 없으면 Claude Code 사용 시 갱신됩니다."
#else
        return "Claude Code 사용 시 갱신됩니다."
#endif
    }

    static var claudeLoadingDetail: String {
#if !TOKENLY_CLAUDE_DEV
        return "Claude 사용량 확인 중"
#else
        return "로컬 수신 파일 확인 중"
#endif
    }

    static var footer: String {
#if TOKENLY_CLAUDE_DEV
        if ClaudeDevelopmentConfiguration.isEnabled {
            return ClaudeDevelopmentConfiguration.isMock
                ? "가상 Claude 데이터 · 실제 계정 조회 없음"
                : "Codex · AGY 자동 갱신 | Claude SDK 개발 검증 중"
        }
#endif
#if !TOKENLY_CLAUDE_DEV
        return "Codex · AGY · Claude 자동 갱신"
#else
        return "Codex · AGY 자동 갱신 | Claude 사용 중 갱신"
#endif
    }

    static var refreshHelp: String {
#if TOKENLY_CLAUDE_DEV
        if ClaudeDevelopmentConfiguration.isEnabled {
            return "Codex·AGY를 조회하고 Claude 개발용 SDK 조회 조건을 확인합니다"
        }
#endif
#if !TOKENLY_CLAUDE_DEV
        return "Codex·AGY·Claude의 조회 조건을 확인합니다"
#else
        return "Codex·AGY는 공식 CLI로 조회하고 Claude는 로컬 상태줄 파일을 다시 읽습니다"
#endif
    }

    /// A stopped or waiting direct route outranks the data label, so statusLine data never hides it.
    static func claudeStatus(_ state: ExternalLoadState, direct: ClaudeDirectRefreshStatus?) -> String? {
        if let direct, direct.isInterrupted {
            switch direct.phase {
            case .paused(.authenticationRequired): return "직접 조회 중지 · 로그인 필요"
            case .paused(.permissionDenied): return "직접 조회 중지 · 권한 확인 필요"
            case .paused(.incompatibleSDK): return "직접 조회 중지 · 업데이트 필요"
            case .paused(.unexpectedModelActivity): return "직접 조회 안전 정지"
            case .paused: return "직접 조회 중지"
            case .rateLimited: return "요청 제한 · 직접 조회 대기"
            case .retryWaiting: return "직접 조회 재시도 대기"
            case .ready, .inFlight: break
            }
        }
        return claudeStatus(state)
    }

    /// Explains a direct-route interruption and the manual refresh outcome; nil while the route is healthy.
    static func claudeDirectDetail(_ status: ClaudeDirectRefreshStatus,
                                   manual: ClaudeManualRetryDecision? = nil) -> String? {
        var lines: [String] = []
        switch status.phase {
        case .ready, .inFlight: break
        case .retryWaiting(let until):
            lines.append("직접 조회가 일시적으로 실패했습니다. \(CompactDateTime.string(for: until)) 이후 자동으로 다시 시도하며, 새로고침으로 바로 재시도할 수 있습니다.")
        case .rateLimited(let until):
            lines.append("Claude 요청 제한으로 \(CompactDateTime.string(for: until))까지 직접 조회를 쉽니다.")
        case .paused(.authenticationRequired):
            lines.append("Claude CLI 로그인이 필요합니다. 터미널에서 claude에 다시 로그인한 뒤 새로고침하세요.")
        case .paused(.permissionDenied):
            lines.append("Claude 계정의 사용량 조회 권한을 확인한 뒤 새로고침하세요.")
        case .paused(.incompatibleSDK):
            lines.append("Claude SDK 응답 형식이 맞지 않아 직접 조회를 멈췄습니다. Tokenly 업데이트가 필요할 수 있습니다.")
        case .paused(.unexpectedModelActivity):
            lines.append("예상하지 않은 모델 활동이 감지되어 안전을 위해 직접 조회를 멈췄습니다. 새로고침으로는 다시 시작하지 않습니다.")
        case .paused(.checkpointUnavailable):
            lines.append("조회 기록 파일을 사용할 수 없어 직접 조회를 멈췄습니다.")
        case .paused:
            lines.append("직접 조회가 반복해서 실패해 멈췄습니다. 새로고침으로 다시 시도할 수 있습니다.")
        }
        if case .refused(let refusal) = manual {
            switch refusal {
            case .inFlight: lines.append("이미 조회 중입니다.")
            case .tooSoon(let until): lines.append("다시 시도는 \(CompactDateTime.string(for: until)) 이후에 가능합니다.")
            case .rateLimited, .safetyStop, .limitedTrial, .checkpointUnavailable: break
            }
        }
        guard !lines.isEmpty else { return nil }
        if status.isInterrupted {
            lines.append(status.lastSuccessAt.map { "마지막 정상 직접 조회 \(CompactDateTime.string(for: $0))" }
                         ?? "정상 직접 조회 기록 없음")
        }
        return lines.joined(separator: "\n")
    }

    static func claudeStatus(_ state: ExternalLoadState) -> String? {
#if !TOKENLY_CLAUDE_DEV
        switch state {
        case .idle: return "자동 갱신 대기"
        case .loading: return "갱신 중"
        case .failure(_, let previous): return previous == nil ? "데이터 없음" : "이전 데이터 · 갱신 지연"
        case .success(let value):
            if case .quotas(let quotas) = value.metrics, quotas.contains(where: { $0.remainingPercent <= 0 }) {
                return "일부 한도 소진"
            }
            return value.source == .directCLI ? "자동 갱신" : "상태줄 데이터"
        }
#else
        switch state {
        case .idle: return "사용 중 갱신"
        case .loading: return "갱신 중"
        case .failure(.claudeStaleData, let previous):
            return previous == nil ? "사용 중 갱신" : "이전 데이터 · 사용 중 갱신"
        case .failure(.setupRequired, let previous), .failure(.noData, let previous):
            return previous == nil ? "사용 중 갱신" : "이전 데이터 · 사용 중 갱신"
        case .failure(_, let previous): return previous == nil ? "데이터 없음" : "이전 데이터 · 사용 중 갱신"
        case .success(let value):
            if case .quotas(let quotas) = value.metrics, quotas.contains(where: { $0.remainingPercent <= 0 }) {
                return "일부 한도 소진"
            }
            return nil
        }
#endif
    }

    static func claudeManualFailure(at date: Date, now: Date = Date()) -> String {
        "새로고침 실패 · \(CompactDateTime.string(for: date, now: now)). 아래는 이전에 받은 데이터입니다."
    }

    static func claudeDetail(_ error: ExternalProviderError) -> String {
        switch error {
        case .claudeStaleData, .noData: return "Claude Code 사용 시 갱신됩니다."
        case .setupRequired: return "Claude Code 연결 설정을 확인하세요."
        default: return error.message
        }
    }

    static func agyStatus(_ state: ExternalLoadState) -> String {
        switch state {
        case .idle: return "데이터 없음"
        case .loading: return "갱신 중"
        case .failure(_, let previous): return previous == nil ? "데이터 없음" : "갱신 지연"
        case .success(let value):
            if case .quotas(let quotas) = value.metrics, AGYQuotaSummary.hasExhaustedBucket(quotas) {
                return "일부 한도 소진"
            }
            return value.source == .directCLI ? "자동 갱신" : "갱신 지연"
        }
    }

    static func agyDetail(_ error: ExternalProviderError) -> String {
        switch error {
        case .staleData: return "최근 갱신이 지연되고 있습니다."
        case .noData: return "표시할 사용량 데이터가 없습니다."
        default: return error.message
        }
    }

    static func agyTimestamp(_ snapshot: ExternalUsageSnapshot) -> String {
        let label = snapshot.source == .directCLI ? "마지막 갱신" : "마지막 수신"
        return "\(label) · \(CompactDateTime.string(for: snapshot.fetchedAt))"
    }
}

enum AGYPopoverPresentation {
    static func geminiQuota(in quotas: [QuotaMetric]) -> QuotaMetric? {
        quotas.first { $0.name == "gemini-weekly" }
    }

    static func missingGeminiMessage(for quotas: [QuotaMetric]) -> String {
        quotas.isEmpty ? "데이터 없음" : "Gemini 한도 정보 없음 · 다른 항목은 정보(i)에서 확인"
    }

    static func infoOrder(_ name: String) -> Int {
        switch name {
        case "gemini-weekly": return 0
        case "3p-weekly": return 1
        default: return 2
        }
    }
}

enum CompactDateTime {
    /// A successful local retrieval time, not the service's internal accounting time.
    static func lastRefreshText(for date: Date, now: Date = Date(),
                                locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        "마지막 갱신 시간 \(string(for: date, now: now, locale: locale, timeZone: timeZone))"
    }

    static func string(for date: Date, now: Date = Date(),
                       locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        calendar.locale = locale
        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.timeZone = timeZone
        dateFormatter.calendar = calendar
        let dayLabel: String
        if calendar.isDate(date, inSameDayAs: now) ||
            calendar.isDate(date, inSameDayAs: calendar.date(byAdding: .day, value: 1, to: now) ?? now) {
            let relative = RelativeDateTimeFormatter()
            relative.locale = locale
            relative.dateTimeStyle = .named
            let days = calendar.isDate(date, inSameDayAs: now) ? 0 : 1
            dayLabel = relative.localizedString(from: DateComponents(day: days))
        } else {
            let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            dateFormatter.setLocalizedDateFormatFromTemplate(sameYear ? "Md" : "yMd")
            dayLabel = dateFormatter.string(from: date)
        }
        let timeFormatter = DateFormatter()
        timeFormatter.locale = locale
        timeFormatter.timeZone = timeZone
        timeFormatter.timeStyle = .short
        return "\(dayLabel) \(timeFormatter.string(from: date))"
    }

    static func fullString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .long
        return formatter.string(from: date)
    }
}

/// Wording for the Codex reset-credit section; dates in Korean local date and time.
enum ResetCreditText {
    static func countText(_ credits: RateLimitResetCredits, now: Date = Date()) -> String {
        let count = credits.usableCount(now: now)
        return count == 0 ? "사용 가능 없음" : "\(count)회 사용 가능"
    }

    /// One line per usable credit, earliest deadline first: "1회차 사용 기한: 10월 30일 오전 4:25".
    /// "만료" was dropped because it read as "already expired".
    static func detailLines(_ credits: RateLimitResetCredits?, now: Date = Date(),
                            timeZone: TimeZone = .current) -> [String] {
        guard let credits else { return ["Codex가 재설정 권한 정보를 제공하지 않았습니다."] }
        guard credits.credits != nil else {
            return credits.usableCount(now: now) > 0 ? ["사용 기한 정보는 제공되지 않았습니다."] : []
        }
        let usable = credits.usableCredits(now: now)
        var lines = usable.enumerated().map { index, credit in
            credit.expiresAt.map { "\(index + 1)회차 사용 기한: \(deadline($0, now: now, timeZone: timeZone))" }
                ?? "\(index + 1)회차 사용 기한 없음"
        }
        // The backend may cap the detail list: say so, rather than let the listed rows look like all credits.
        let missing = credits.usableCount(now: now) - usable.count
        if missing > 0 { lines.append("나머지 \(missing)회는 사용 기한 정보가 제공되지 않았습니다.") }
        return lines
    }

    /// "10월 30일 오전 4:25"; the year is added only when it differs from the current one.
    static func deadline(_ date: Date, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = timeZone
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.dateFormat = sameYear ? "M월 d일 a h:mm" : "yyyy년 M월 d일 a h:mm"
        return formatter.string(from: date)
    }
}

/// Wording for Claude's limit resets ("제한 초기화") and extra usage. Display only.
enum ClaudeResetText {
    static let help = "Claude 앱 설정 → 사용량의 '제한 초기화'와 같은 정보입니다. Tokenly는 표시만 하며 초기화를 사용하지 않습니다."

    static func countText(_ resets: ClaudeLimitResets, now: Date = Date()) -> String {
        guard case .reported(_, let session) = resets else { return "정보 없음" }
        let count = resets.usableCount(now: now)
        if count > 0 { return "\(count)회 사용 가능" }
        if session?.available == true { return "세션 초기화 가능" }
        return "현재 초기화 없음"
    }

    /// One line per usable grant, soonest deadline first, then the session-reset offer if any.
    static func detailLines(_ resets: ClaudeLimitResets, now: Date = Date(),
                            timeZone: TimeZone = .current) -> [String] {
        guard case .reported(_, let session) = resets else {
            return ["Claude CLI가 제한 초기화 정보를 제공하지 않았습니다."]
        }
        var lines = resets.usableGrants(now: now).enumerated().map { index, grant -> String in
            var parts = ["\(grant.label ?? "\(index + 1)번째 초기화") \(grant.resetsLeft)회"]
            if let start = grant.startsAt, start > now {
                parts.append("\(ResetCreditText.deadline(start, now: now, timeZone: timeZone))부터")
            }
            parts.append(grant.endsAt.map { "사용 기한 \(ResetCreditText.deadline($0, now: now, timeZone: timeZone))" }
                         ?? "사용 기한 없음")
            if grant.paused { parts.append("일시 중지") }
            return parts.joined(separator: " · ")
        }
        if let session {
            if session.available {
                lines.append("세션 한도 초기화: 지금 사용 가능")
            } else if let next = session.nextAvailableAt, next > now {
                lines.append("세션 한도 초기화: \(ResetCreditText.deadline(next, now: now, timeZone: timeZone)) 이후 가능")
            }
        }
        return lines
    }

    static func extraUsageText(_ extra: ClaudeExtraUsage) -> String {
        switch extra.isEnabled {
        case .none: return "설정 없음"
        case .some(false): return "꺼짐"
        case .some(true):
            guard let used = extra.usedPercent else { return "켜짐" }
            return "켜짐 · 월 한도 \(Int(used.rounded()))% 사용"
        }
    }
}
