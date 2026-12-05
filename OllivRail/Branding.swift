import SwiftUI
import UIKit

/// Light vibrations on the main interactions.
@MainActor enum RailHaptics {
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

extension RailTheme {
    /// Soft champagne gold used by the OllivRail mark.
    static var gold: LinearGradient {
        let colors: [Color]
        switch AppTheme.current {
        case .gold: colors = [Color(red: 0.97, green: 0.87, blue: 0.62), Color(red: 0.80, green: 0.64, blue: 0.36)]
        case .bordeaux: colors = [Color(red: 0.98, green: 0.72, blue: 0.82), Color(red: 0.76, green: 0.30, blue: 0.48)]
        case .retro: colors = [Color(red: 1, green: 0.76, blue: 0.40), Color(red: 0.86, green: 0.42, blue: 0.14)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// OllivRail emblem: a fine gold ring framing two rails that converge
/// towards a small four-point spark on the horizon.
struct OllivRailEmblem: View {
    var body: some View {
        GeometryReader { geometry in
            let s = min(geometry.size.width, geometry.size.height) / 100
            ZStack {
                Circle()
                    .stroke(RailTheme.gold, lineWidth: 5 * s)
                    .padding(3 * s)
                // Rails converging to the horizon.
                Path { path in
                    path.move(to: CGPoint(x: 30 * s, y: 80 * s)); path.addLine(to: CGPoint(x: 47 * s, y: 44 * s))
                    path.move(to: CGPoint(x: 70 * s, y: 80 * s)); path.addLine(to: CGPoint(x: 53 * s, y: 44 * s))
                }
                .stroke(RailTheme.ink, style: StrokeStyle(lineWidth: 4.2 * s, lineCap: .round))
                // Sleepers, thinner as they recede.
                Path { path in
                    for (y, half) in [(72.0, 15.0), (61.0, 10.5), (52.0, 7.0)] {
                        path.move(to: CGPoint(x: (50 - half) * s, y: y * s))
                        path.addLine(to: CGPoint(x: (50 + half) * s, y: y * s))
                    }
                }
                .stroke(RailTheme.ink.opacity(0.55), style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round))
                // Four-point spark on the horizon.
                Path { path in
                    let c = CGPoint(x: 50 * s, y: 31 * s), r = 10 * s, w = 2.2 * s
                    path.move(to: CGPoint(x: c.x, y: c.y - r))
                    path.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + w, y: c.y - w))
                    path.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x + w, y: c.y + w))
                    path.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - w, y: c.y + w))
                    path.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x - w, y: c.y - w))
                    path.closeSubpath()
                }
                .fill(RailTheme.gold)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct OllivRailWordmark: View {
    var body: some View {
        HStack(spacing: 8) {
            OllivRailEmblem().frame(width: 30, height: 30)
            HStack(spacing: 1) {
                Text("Next").font(.system(size: 22, weight: .light)).foregroundStyle(RailTheme.ink)
                Text("Stop").font(.system(size: 22, weight: .semibold)).foregroundStyle(RailTheme.gold)
            }
            .tracking(0.4)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("NextStop")
    }
}
