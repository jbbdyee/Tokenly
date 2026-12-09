import AppKit
import SwiftUI

struct UsageMenuView: View {
    @State private var showsRefreshInfo = false
    @ObservedObject var store: UsageStore
    @ObservedObject var externalStore: ExternalProviderStore
    @ObservedObject var displaySettings: ProviderDisplaySettings
    @ObservedObject var updateChecker: UpdateChecker
    let settingsWindow: SettingsWindowManager
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) var colorScheme
    /// Whether the popover window is on screen; the low-state sparkle animates only while it is.
    @State private var isOnScreen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Tokenly").font(.headline)
                Spacer()
                Button { store.refresh(); externalStore.refreshSelected(force: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(UsagePopoverCopy.refreshHelp)
                .accessibilityLabel("모든 서비스 새로고침")
                Button { settingsWindow.show(openSettings: openSettings.callAsFunction) } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("설정 열기")
                .accessibilityLabel("설정 열기")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Divider()

            if needsBoundedProviderScroll {
                ScrollView { providerSections }
                    .frame(height: max(180, (NSScreen.main?.visibleFrame.height ?? 700) - 170))
            } else {
                providerSections
            }

            if let release = updateChecker.available {
                Divider()
                Button { NSWorkspace.shared.open(release.url) } label: {
                    Label(UpdateCheckCopy.available(tag: release.tag), systemImage: "arrow.down.circle")
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("GitHub Release 페이지를 브라우저에서 엽니다. 설치는 직접 합니다.")
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            Divider()
            HStack {
                Text(UsagePopoverCopy.footer)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button { showsRefreshInfo.toggle() } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderless)
                .help("갱신 방식 안내")
                .accessibilityLabel("갱신 방식 안내")
                .popover(isPresented: $showsRefreshInfo) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("갱신 방식").font(.headline)
                        Text("Codex는 1분 조건, AGY는 5분 조건으로 자동 조회합니다.")
#if TOKENLY_CLAUDE_DEV
                    if ClaudeDevelopmentConfiguration.isEnabled {
                        Text(ClaudeDevelopmentConfiguration.isMock
                             ? "가상 데이터 검증: 실제 Claude 계정 조회가 아닙니다. SDK 조회와 상태줄 대체 표시를 시험합니다."
                             : "Claude 개발 검증 앱: SDK 조회와 Claude Code 상태줄 수신을 구분해 표시합니다. SDK 조회 실패 시 이전 데이터나 상태줄 데이터를 사용할 수 있습니다.")
                        Text(ClaudeDevelopmentConfiguration.isMock
                             ? (ClaudeDevelopmentConfiguration.isMockSixty
                                ? "가상 SDK 조회는 성공 후 60초에 한 번 더, 최대 2회 실행합니다. 실제 계정 조회가 아닙니다."
                                : "가상 검증은 첫 조회만 실행합니다. 선택한 간격은 실제 SDK 조회가 아닙니다.")
                             : "Claude SDK 조회 조건: \(Int(externalStore.automaticTickInterval))초 · 화면 표시는 별도로 갱신됩니다.")
                    } else {
                        Text("Claude는 Claude Code 사용 중 전달된 한도를 표시합니다. 앱에서 서버에 직접 조회하지 않습니다.")
                    }
#else
                    Text("Claude는 성공한 SDK 조회 완료 후 최소 1분이 지나면 다시 조회합니다. 실패하거나 실행 환경이 없으면 기존 상태줄 데이터를 대신 표시합니다.")
#endif
                        Text("AGY 직접 조회가 실패하면 상태줄 수신값을 대신 표시할 수 있습니다.")
                        if let date = externalStore.agySourceTimes[.directCLI] {
                            Text("AGY 직접 조회 마지막 성공: \(CompactDateTime.string(for: date))")
                        }
                        if let date = externalStore.agySourceTimes[.statusLine] {
                            Text("AGY 상태줄 마지막 수신: \(CompactDateTime.string(for: date))")
                        }
                        Text("마지막 갱신은 AGY 직접 조회 성공 시각, 마지막 조회는 Claude SDK 조회 성공 시각(Claude CLI가 저장해 둔 값으로 답할 수 있음), 마지막 수신은 상태줄 데이터 수신 시각입니다. 다시 읽기만 해서는 시각이 바뀌지 않습니다.")
                        Text("Claude는 마지막 수신 후 15분이 지나면 이전 데이터로 표시합니다. AGY도 오래된 대체 데이터는 최신 조회로 표시하지 않습니다.")
                        if !agyInfoQuotas.isEmpty {
                            Divider()
                            Text("AGY 원본 한도 항목").font(.caption.weight(.semibold))
                            ForEach(agyInfoQuotas) { quota in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(quota.name).font(.caption.weight(.medium))
                                    Text("\(Int(quota.remainingPercent.rounded()))% 남음 · \(resetText(quota.resetsAt))")
                                        .monospacedDigit()
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Text("Gemini는 그룹 표시 이름입니다. 두 ID의 정확한 그룹 의미와 개별 모델 사용 가능 여부는 공식적으로 확인되지 않았습니다.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.caption)
                    .frame(width: 280, alignment: .leading)
                    .padding(14)
                }
                Spacer()
                Button("종료") { NSApp.terminate(nil) }.buttonStyle(.borderless)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .background(WindowVisibilityReporter(handle: nil) { visible in
            Task { @MainActor in isOnScreen = visible }
        })
        .environment(\.remainingSparkleActive, isOnScreen)
        .frame(width: 340)
        .background(.regularMaterial)
    }

    private var needsBoundedProviderScroll: Bool {
        let expandedCount = (displaySettings.showsCodex && displaySettings.codexExpanded ? 1 : 0)
            + (displaySettings.showsAGY && displaySettings.agyExpanded ? 1 : 0)
            + (displaySettings.showsClaude && displaySettings.claudeExpanded ? 1 : 0)
        return expandedCount >= 2 && (NSScreen.main?.visibleFrame.height ?? 700) < 750
    }

    private var providerSections: some View {
        VStack(alignment: .leading, spacing: 0) {
                if displaySettings.visibleSupportedProviders.isEmpty {
                    Label("표시할 서비스가 없습니다. 설정에서 표시를 켜세요.", systemImage: "eye.slash")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 14)
                }
                if displaySettings.showsCodex {
                    section("Codex", summary: codexSummary, status: codexStatus,
                            expanded: $displaySettings.codexExpanded) { codexDetails }
                }
                if displaySettings.showsCodex && displaySettings.showsClaude { Divider() }
                if displaySettings.showsClaude {
                    section("Claude", summary: claudeSummary, status: claudeStatus,
                            expanded: $displaySettings.claudeExpanded) { claudeDetails }
                }
                if displaySettings.showsAGY {
                    if displaySettings.showsCodex || displaySettings.showsClaude { Divider() }
                    section("Google Antigravity", summary: nil, status: agyStatus,
                            expanded: $displaySettings.agyExpanded) { agyDetails }
                }
        }
        .padding(.horizontal, 14)
    }

    private func section<Details: View>(
        _ title: String, summary: String?, status: String?, expanded: Binding<Bool>,
        @ViewBuilder details: () -> Details
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.wrappedValue.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let summary {
                        Text(summary)
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([title, summary, expanded.wrappedValue ? "접기" : "펼치기"]
                .compactMap { $0 }.joined(separator: ", "))
            if let status {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
            }
            if expanded.wrappedValue { details().padding(.top, 10) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 11)
    }

    func quotaRows(_ quotas: [QuotaMetric]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(quotas) { quota in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Gemini")
                            .font(.caption.weight(.medium))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        RemainingPercentLabel(percent: quota.remainingPercent)
                    }
                    ProgressView(value: quota.remainingPercent, total: 100)
                        .tint(color(for: RemainingLevel(percent: quota.remainingPercent)))
                        .remainingLevelFill(percent: quota.remainingPercent, level: RemainingLevel(percent: quota.remainingPercent),
                                            dark: colorScheme == .dark)
                        .accessibilityLabel("Gemini 그룹 남은 한도")
                        .accessibilityValue(RemainingLevelCopy.accessibilityValue(quota.remainingPercent))
                    Text(resetText(quota.resetsAt))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(quota.resetsAt.map(CompactDateTime.fullString) ?? "초기화 시각 미제공")
                }
            }
        }
    }

    func resetText(_ date: Date?) -> String {
        guard let date else { return "초기화 시각 미제공" }
        return "초기화 \(CompactDateTime.string(for: date))"
    }

    /// Native tint under the drawn fill (`remainingLevelFill` paints over it). Healthy uses RAM's mint (UI colour
    /// harmony, 2026-10-29); caution and low use the AI-only cream and pearl (v0.4.1), so RAM's amber is untouched.
    func color(for level: RemainingLevel) -> Color {
        let dark = colorScheme == .dark
        switch level {
        case .healthy: return HarmonyPalette.mint(dark: dark).color
        case .caution: return AIWarningPalette.cream(dark: dark).color
        case .low: return AIWarningPalette.pearl[0].color
        }
    }
}
