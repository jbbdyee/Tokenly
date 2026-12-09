import AppKit
import SwiftUI

extension UsageMenuView {
    var claudeSummary: String {
        switch externalStore.state(for: .claude) {
        case .idle: return "수신 대기"
        case .loading: return "조회 중"
        case .success(let value): return claudeSummary(value)
        case .failure(.claudeStaleData, let previous): return previous.map(claudeSummary) ?? "최신 데이터 없음"
        case .failure(_, let previous): return previous.map(claudeSummary) ?? "조회 불가"
        }
    }

    func claudeSummary(_ snapshot: ExternalUsageSnapshot) -> String {
        guard case .quotas(let quotas) = snapshot.metrics else { return "한도 데이터 없음" }
        return quotas.map { "\($0.name == "5시간 한도" ? "5h" : "7d") \(Int($0.remainingPercent.rounded()))%" }
            .joined(separator: " · ")
    }

    var claudeStatus: String? {
#if !TOKENLY_CLAUDE_DEV
        UsagePopoverCopy.claudeStatus(externalStore.state(for: .claude), direct: externalStore.claudeDirectStatus)
#else
        UsagePopoverCopy.claudeStatus(externalStore.state(for: .claude))
#endif
    }

    var claudeDetails: some View {
        VStack(alignment: .leading, spacing: 9) {
#if !TOKENLY_CLAUDE_DEV
            if let direct = externalStore.claudeDirectStatus,
               let notice = UsagePopoverCopy.claudeDirectDetail(direct, manual: externalStore.claudeManualRetry) {
                Text(notice).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failed = externalStore.claudeManualFailureAt {
                Text(UsagePopoverCopy.claudeManualFailure(at: failed)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(CompactDateTime.fullString(for: failed))
            }
#endif
            switch externalStore.state(for: .claude) {
            case .idle: Text(UsagePopoverCopy.claudeIdleDetail).font(.caption).foregroundStyle(.secondary)
            case .loading: ProgressView(UsagePopoverCopy.claudeLoadingDetail).controlSize(.small).font(.caption)
            case .failure(let error, let previous):
                Text(UsagePopoverCopy.claudeDetail(error)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if let previous {
                    claudeMetrics(previous.metrics)
                    claudeExtrasSection(previous.claudeExtras)
                    Text("이전 데이터 · \(claudeReceipt(previous))")
                        .font(.caption2).foregroundStyle(.secondary)
                        .help(CompactDateTime.fullString(for: previous.fetchedAt))
                }
            case .success(let value):
                claudeMetrics(value.metrics)
                claudeExtrasSection(value.claudeExtras)
                Text(claudeReceipt(value))
                    .font(.caption2).foregroundStyle(.secondary)
                    .help(CompactDateTime.fullString(for: value.fetchedAt))
            }
        }
    }

    func claudeReceipt(_ snapshot: ExternalUsageSnapshot) -> String {
#if TOKENLY_CLAUDE_DEV
        if ClaudeDevelopmentConfiguration.isEnabled,
           let direct = snapshot.sourceTimes[.directCLI] {
            let prefix = ClaudeDevelopmentConfiguration.isMock ? "가상 SDK 조회" : "SDK 조회"
            var pieces = ["\(prefix) 마지막 성공 \(CompactDateTime.string(for: direct))"]
            if let feed = snapshot.sourceTimes[.statusLine] {
                pieces.append("상태줄 마지막 수신 \(CompactDateTime.string(for: feed))")
            }
            return pieces.joined(separator: " · ")
        }
#endif
#if !TOKENLY_CLAUDE_DEV
        if let direct = snapshot.sourceTimes[.directCLI] {
            // "조회": when Tokenly last asked. The CLI may answer from its own stored snapshot, so this is
            // not the time Anthropic last updated the numbers (2026-11-06 record).
            let receipt = "마지막 조회 \(CompactDateTime.string(for: direct))"
            if let feed = snapshot.sourceTimes[.statusLine] {
                return receipt + " · 마지막 수신 \(CompactDateTime.string(for: feed))"
            }
            return receipt
        }
        return "상태줄 데이터 · 마지막 수신 \(CompactDateTime.string(for: snapshot.fetchedAt))"
#else
        return "마지막 수신 \(CompactDateTime.string(for: snapshot.fetchedAt))"
#endif
    }

    @ViewBuilder
    func claudeMetrics(_ metrics: ExternalMetrics) -> some View {
        if case .quotas(let quotas) = metrics { claudeQuotaRows(quotas) }
    }

    /// Model windows, limit resets and extra usage from the direct SDK route; nothing without it.
    @ViewBuilder
    func claudeExtrasSection(_ extras: ClaudeAccountExtras?) -> some View {
        if let extras {
            if !extras.modelWindows.isEmpty { claudeQuotaRows(extras.modelWindows) }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("제한 초기화").font(.caption.weight(.medium))
                    Spacer()
                    Text(ClaudeResetText.countText(extras.limitResets))
                        .font(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(extras.limitResets.usableCount(now: Date()) > 0 ? .primary : .secondary)
                }
                ForEach(ClaudeResetText.detailLines(extras.limitResets), id: \.self) { line in
                    Text(line).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .help(ClaudeResetText.help)
            if let extra = extras.extraUsage {
                HStack {
                    Text("추가 사용량").font(.caption.weight(.medium))
                    Spacer()
                    Text(ClaudeResetText.extraUsageText(extra)).font(.caption).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .help("Claude 앱 설정 → 사용량의 사용 크레딧입니다. 금액 단위가 응답에 명시되지 않아 비율만 표시합니다.")
            }
        }
    }

    func claudeQuotaRows(_ quotas: [QuotaMetric]) -> some View {
        Group {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(quotas) { quota in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(quota.name).font(.caption.weight(.medium))
                            Spacer()
                            RemainingPercentLabel(percent: quota.remainingPercent)
                        }
                        ProgressView(value: quota.remainingPercent, total: 100)
                            .tint(color(for: RemainingLevel(percent: quota.remainingPercent)))
                            .remainingLevelFill(percent: quota.remainingPercent, level: RemainingLevel(percent: quota.remainingPercent),
                                                dark: colorScheme == .dark)
                            .accessibilityLabel("Claude \(quota.name) 남은 한도")
                            .accessibilityValue(RemainingLevelCopy.accessibilityValue(quota.remainingPercent))
                        Text(resetText(quota.resetsAt))
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(quota.resetsAt.map(CompactDateTime.fullString) ?? "초기화 시각 미제공")
                    }
                }
            }
        }
    }
}
