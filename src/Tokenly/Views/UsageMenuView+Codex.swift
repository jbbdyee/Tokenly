import AppKit
import SwiftUI

extension UsageMenuView {
    var codexSummary: String {
        if let snapshot = store.snapshot { return snapshot.menuBarSummary ?? "한도 데이터 없음" }
        if store.isRefreshing { return "조회 중" }
        return store.errorMessage == nil ? "데이터 없음" : "조회 실패"
    }

    var codexStatus: String? {
        if store.errorMessage != nil { return store.snapshot == nil ? "연결 오류" : "조회 실패 · 이전 데이터" }
        if store.isRefreshing { return "갱신 중" }
        if store.snapshot?.windows.contains(where: { $0.remainingPercent <= 0 }) == true { return "일부 한도 소진" }
        return nil
    }

    var codexDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.isRefreshing { ProgressView("조회 중").controlSize(.small).font(.caption) }
            if let message = store.errorMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let snapshot = store.snapshot, !snapshot.windows.isEmpty {
                ForEach(UsageWindowKind.allCases) { kind in codexWindow(kind, snapshot: snapshot) }
                resetCreditsSection(snapshot.resetCredits)
                Text(CompactDateTime.lastRefreshText(for: snapshot.fetchedAt))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(CompactDateTime.fullString(for: snapshot.fetchedAt))
            } else if !store.isRefreshing && store.errorMessage == nil {
                Text("표시할 한도 데이터가 없습니다.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// ChatGPT rate-limit reset credits (read-only), shown only inside the expanded Codex section.
    func resetCreditsSection(_ credits: RateLimitResetCredits?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("사용 한도 재설정").font(.caption.weight(.medium))
                Spacer()
                if let credits {
                    Text(ResetCreditText.countText(credits))
                        .font(.caption.weight(.semibold)).monospacedDigit()
                } else {
                    Text("정보 없음").font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(ResetCreditText.detailLines(credits), id: \.self) { line in
                Text(line).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    func codexWindow(_ kind: UsageWindowKind, snapshot: UsageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(kind.title).font(.caption.weight(.medium))
                Spacer()
                if let window = snapshot.window(kind) {
                    RemainingPercentLabel(percent: window.remainingPercent)
                } else {
                    Text("데이터 없음").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let window = snapshot.window(kind) {
                ProgressView(value: window.remainingPercent, total: 100)
                    .tint(color(for: window.remainingLevel))
                    .remainingLevelFill(percent: window.remainingPercent, level: window.remainingLevel, dark: colorScheme == .dark)
                    .accessibilityLabel("\(kind.title) 남은 한도")
                    .accessibilityValue(RemainingLevelCopy.accessibilityValue(window.remainingPercent, decimals: 1))
                Text("사용 \(String(format: "%.1f%%", window.usedPercent)) · \(resetText(window.resetsAt))")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(window.resetsAt.map(CompactDateTime.fullString) ?? "초기화 시각 미제공")
            }
        }
    }
}
