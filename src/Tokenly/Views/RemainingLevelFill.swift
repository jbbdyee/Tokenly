import AppKit
import SwiftUI

/// Every AI remaining-limit bar gets a drawn fill over the native bar (UI colour harmony, 2026-10-29; v0.4.1). The
/// native linear `ProgressView` takes one tint colour only, so the bar itself is kept (size, track, rounding, position
/// and accessibility unchanged) and the fill is drawn over it: a capsule of the track's height, vertically centred,
/// whose width is the remaining fraction, starting at the leading edge like the native fill.
/// Healthy: RAM's mint → blue → lavender. Caution: cream yellow. Low: pearl white with sparkles (`PearlSparkles`).
/// In light mode the cream and pearl fills get a 1 pt edge so they do not disappear into the light track.
extension View {
    func remainingLevelFill(percent: Double, level: RemainingLevel, dark: Bool) -> some View {
        overlay(alignment: .leading) {
            GeometryReader { geometry in
                let width = geometry.size.width * HealthyGradientFill.fraction(percent)
                let height = min(HealthyGradientFill.trackHeight, geometry.size.height)
                ZStack(alignment: .leading) {
                    if width > 0 {
                        Capsule()
                            .fill(AIWarningPalette.fill(level, dark: dark))
                            .overlay(Capsule().strokeBorder(AIWarningPalette.edge(level, dark: dark), lineWidth: 1))
                            .shadow(color: AIWarningPalette.glow(level, dark: dark), radius: 3)
                            .frame(width: width, height: height)
                    }
                    if level == .low {
                        PearlSparkles(fillWidth: width, trackHeight: height, dark: dark)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// AI remaining-limit warning colours (v0.4.1, design B "반짝이는 펄"). Separate from `HarmonyPalette.amber`, which the
/// RAM pressure badge shares, so the system monitor's warning colours do not change. Thresholds stay in `RemainingLevel`.
enum AIWarningPalette {
    private static func hex(_ value: UInt32) -> AuroraPalette.RGB { HarmonyPalette.hex(value) }
    /// Caution cream yellow: #FFF0C4 dark, #F6E2A6 light; the fill fades down from #FFFAF0 at the top.
    static func cream(dark: Bool) -> AuroraPalette.RGB { hex(dark ? 0xFFF0C4 : 0xF6E2A6) }
    static let creamHighlight = hex(0xFFFAF0)
    /// Low pearl white, left to right: white → faint lavender → faint aqua → warm white.
    static let pearl = [hex(0xFFFFFF), hex(0xF5EFFF), hex(0xEEF8FB), hex(0xFFFDF5)]
    /// Star and "부족" ink: near-white lavender in dark mode, #5F5490 (about 7:1 on the light popover) in light mode.
    static func pearlInk(dark: Bool) -> AuroraPalette.RGB { hex(dark ? 0xF6F2FF : 0x5F5490) }
    /// Popover sparkles: white in dark mode, #7D6CC4 in light mode so they show against the light track.
    static func spark(dark: Bool) -> AuroraPalette.RGB { hex(dark ? 0xFFFFFF : 0x7D6CC4) }
    /// The pearl sheen: a lavender and an aqua band.
    static func sheen(dark: Bool) -> [Color] {
        dark ? [hex(0xC4B2FF).color.opacity(0.85), hex(0xAAE8F6).color.opacity(0.8)]
             : [hex(0xBAA8FF).color.opacity(0.75), hex(0xA0DEEC).color.opacity(0.7)]
    }

    static func fill(_ level: RemainingLevel, dark: Bool) -> LinearGradient {
        switch level {
        case .healthy:
            return LinearGradient(colors: HarmonyPalette.progressGradient(dark: dark), startPoint: .leading, endPoint: .trailing)
        case .caution:
            return LinearGradient(stops: [.init(color: creamHighlight.color, location: 0),
                                          .init(color: cream(dark: dark).color, location: 0.7)],
                                  startPoint: .top, endPoint: .bottom)
        case .low:
            return LinearGradient(stops: zip(pearl, [0, 0.38, 0.7, 1]).map { .init(color: $0.0.color, location: $0.1) },
                                  startPoint: .leading, endPoint: .trailing)
        }
    }

    /// 1 pt edge in light mode only: gold on cream, lavender grey on pearl. Healthy keeps no edge.
    static func edge(_ level: RemainingLevel, dark: Bool) -> Color {
        guard !dark else { return .clear }
        switch level {
        case .healthy: return .clear
        case .caution: return hex(0x966C18).color.opacity(0.6)
        case .low: return hex(0x5C508C).color.opacity(0.55)
        }
    }

    /// A soft glow lifts the pearl off the dark track; nothing elsewhere.
    static func glow(_ level: RemainingLevel, dark: Bool) -> Color {
        dark && level == .low ? hex(0xEBE1FF).color.opacity(0.55) : .clear
    }
}


/// "12% 남음", or "✦ 12% 남음 · 부족" at or below 20 %, so the low state is never colour alone. Same caption font.
struct RemainingPercentLabel: View {
    let percent: Double
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let ink = AIWarningPalette.pearlInk(dark: colorScheme == .dark).color
        HStack(spacing: 3) {
            if RemainingLevelCopy.isLow(percent) {
                SparkleShape().fill(ink).frame(width: 8, height: 8)
            }
            Text(RemainingLevelCopy.percentText(percent))
                .font(.caption.weight(.semibold)).monospacedDigit()
            if RemainingLevelCopy.isLow(percent) {
                Text(RemainingLevelCopy.lowSuffix).font(.caption.weight(.semibold)).foregroundStyle(ink)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(RemainingLevelCopy.spoken(percent))
    }
}

enum RemainingLevelCopy {
    static let lowSuffix = "· 부족"
    static func isLow(_ percent: Double) -> Bool { RemainingLevel(percent: percent) == .low }
    static func percentText(_ percent: Double) -> String { "\(Int(percent.rounded()))% 남음" }
    /// What the popover row reads, with the star written as ✦.
    static func displayText(_ percent: Double) -> String {
        isLow(percent) ? "✦ \(percentText(percent)) \(lowSuffix)" : percentText(percent)
    }
    static func spoken(_ percent: Double) -> String {
        isLow(percent) ? "\(percentText(percent)), 한도 부족" : percentText(percent)
    }
    static func accessibilityValue(_ percent: Double, decimals: Int = 0) -> String {
        let value = String(format: "%.\(decimals)f퍼센트", percent)
        return isLow(percent) ? "\(value), 한도 부족" : value
    }
}

enum HealthyGradientFill {
    /// The native linear bar draws an 8 pt capsule track centred in a taller (20 pt) frame. There is no API for the
    /// track height; 8 pt was measured pixel by pixel on macOS 27 (track and native fill rows identical).
    static let trackHeight: CGFloat = 8

    /// Remaining percent → fill fraction, as the native bar clamps it (0...1).
    static func fraction(_ percent: Double) -> CGFloat {
        guard percent.isFinite else { return 0 }
        return CGFloat(min(max(percent / 100, 0), 1))
    }
}
