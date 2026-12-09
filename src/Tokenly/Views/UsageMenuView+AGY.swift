import AppKit
import SwiftUI

extension UsageMenuView {
    var agyInfoQuotas: [QuotaMetric] {
        let state = externalStore.state(for: .antigravity)
        let snapshot = state.snapshot ?? externalStore.settledState(for: .antigravity).snapshot
        guard let snapshot, case .quotas(let quotas) = snapshot.metrics else { return [] }
        return quotas.sorted { AGYPopoverPresentation.infoOrder($0.name) < AGYPopoverPresentation.infoOrder($1.name) }
    }

    var agyStatus: String? {
        UsagePopoverCopy.agyStatus(externalStore.state(for: .antigravity))
    }

    var agyDetails: some View {
        VStack(alignment: .leading, spacing: 9) {
            switch externalStore.state(for: .antigravity) {
            case .idle: Text("데이터 없음").font(.caption).foregroundStyle(.secondary)
            case .loading: ProgressView("갱신 중").controlSize(.small).font(.caption)
            case .failure(let error, let previous):
                Text(UsagePopoverCopy.agyDetail(error)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if let previous {
                    agyMetrics(previous.metrics)
                    Text("이전 데이터 · \(UsagePopoverCopy.agyTimestamp(previous))")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(CompactDateTime.fullString(for: previous.fetchedAt))
                }
            case .success(let value):
                agyMetrics(value.metrics)
                Text(UsagePopoverCopy.agyTimestamp(value))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(CompactDateTime.fullString(for: value.fetchedAt))
            }
        }
    }

    @ViewBuilder
    func agyMetrics(_ metrics: ExternalMetrics) -> some View {
        if case .quotas(let quotas) = metrics {
            if let gemini = AGYPopoverPresentation.geminiQuota(in: quotas) {
                quotaRows([gemini])
            } else {
                Text(AGYPopoverPresentation.missingGeminiMessage(for: quotas))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
