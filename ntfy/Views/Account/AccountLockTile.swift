// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// The account's mark: a lock in a tile of the app icon's emerald glass. On appear it settles in, the shackle
/// closes and one highlight crosses the glass, once. With Reduce Motion it is simply there, closed.
/// Decorative: VoiceOver skips it. Reused by the account page and the recovery-code screen.
struct AccountLockTile: View {
    var size: CGFloat = 64
    /// False draws the closed tile with no motion (a list row, a second appearance).
    var animated = true

    /// The app icon's gradient (AppIcon.icon: #3EE0A0 to #0E9F6E).
    static let emeraldTop = Color(red: 0x3E / 255, green: 0xE0 / 255, blue: 0xA0 / 255)
    static let emeraldBottom = Color(red: 0x0E / 255, green: 0x9F / 255, blue: 0x6E / 255)
    /// The emboss under the glyph, a shade below the tile's base.
    static let emeraldDeep = Color(red: 0x05 / 255, green: 0x5C / 255, blue: 0x40 / 255)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var settled = false
    @State private var closed = false
    @State private var sweep: CGFloat = 0
    @State private var played = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
    }

    var body: some View {
        ZStack {
            shape.fill(LinearGradient(colors: [Self.emeraldTop, Self.emeraldBottom], startPoint: .top, endPoint: .bottom))
            // Frost: light gathers at the upper left, as on the icon's glass bubble.
            shape.fill(RadialGradient(colors: [.white.opacity(0.32), .white.opacity(0)],
                                      center: UnitPoint(x: 0.28, y: 0.08), startRadius: 0, endRadius: size * 0.85))
            // The soft top highlight.
            shape.fill(LinearGradient(stops: [
                .init(color: .white.opacity(0.26), location: 0),
                .init(color: .white.opacity(0.06), location: 0.46),
                .init(color: .white.opacity(0), location: 0.5)
            ], startPoint: .top, endPoint: .bottom))
            glyph
            highlightSweep
            // The 1 px inner rim light, brightest along the top edge.
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0.12), .white.opacity(0.28)],
                                              startPoint: .top, endPoint: .bottom), lineWidth: 1)
        }
        .frame(width: size, height: size)
        .compositingGroup()
        .shadow(color: Self.emeraldBottom.opacity(colorScheme == .dark ? 0.5 : 0.38),
                radius: size * 0.2, x: 0, y: size * 0.1)
        .scaleEffect(settled ? 1 : 0.85)
        .accessibilityHidden(true)
        .onAppear(perform: play)
    }

    private var glyphFont: Font { .system(size: size * 0.42, weight: .semibold) }

    @ViewBuilder private var glyph: some View {
        Group {
            if #available(iOS 18.0, *) {
                // Magic replace moves the shackle down into the body instead of swapping two pictures.
                Image(systemName: closed ? "lock.fill" : "lock.open.fill")
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
            } else if #available(iOS 17.0, *) {
                Image(systemName: closed ? "lock.fill" : "lock.open.fill")
                    .contentTransition(.symbolEffect(.replace.downUp.byLayer))
            } else {
                // iOS 15 and 16: a crossfade while the lock drops 2 pt into place.
                ZStack {
                    Image(systemName: "lock.open.fill").opacity(closed ? 0 : 1)
                    Image(systemName: "lock.fill").opacity(closed ? 1 : 0)
                }
                .offset(y: closed ? 0 : -2)
            }
        }
        .font(glyphFont)
        .foregroundColor(.white)
        // Embossed: a crisp darker edge under the glyph and a soft fall-off below it.
        .shadow(color: Self.emeraldDeep.opacity(0.55), radius: 0, x: 0, y: max(1, size / 64))
        .shadow(color: Self.emeraldDeep.opacity(0.3), radius: size * 0.05, x: 0, y: size * 0.03)
    }

    /// One band of light crossing the glass, from the upper left to the lower right.
    private var highlightSweep: some View {
        LinearGradient(stops: [
            .init(color: .white.opacity(0), location: 0),
            .init(color: .white.opacity(0.55), location: 0.5),
            .init(color: .white.opacity(0), location: 1)
        ], startPoint: .leading, endPoint: .trailing)
            .frame(width: size * 0.45, height: size * 2)
            .rotationEffect(.degrees(24))
            .offset(x: -size * 1.1 + sweep * size * 2.2)
            .blendMode(.plusLighter)
            .opacity(sweep > 0 && sweep < 1 ? 1 : 0)
            .frame(width: size, height: size)
            .clipShape(shape)
            .allowsHitTesting(false)
    }

    private func play() {
        guard !played else { return }
        played = true
        guard animated, !reduceMotion else {
            settled = true
            closed = true
            return
        }
        // Appear fires as the sheet starts to rise; the shackle waits until the sheet has arrived (~0.5 s),
        // so the open lock is seen before it closes.
        withAnimation(.spring(response: 0.5, dampingFraction: 0.62).delay(0.2)) { settled = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
            withAnimation(.easeOut(duration: 0.3)) { closed = true }
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.7)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
            sweep = 0.001
            withAnimation(.easeInOut(duration: 0.9)) { sweep = 0.999 }
        }
    }
}

struct AccountLockTile_Previews: PreviewProvider {
    static var previews: some View {
        HStack(spacing: 24) {
            AccountLockTile(animated: false)
            AccountLockTile(size: 40, animated: false)
        }
        .padding(40)
        .previewLayout(.sizeThatFits)
        AccountLockTile(animated: false).padding(40).preferredColorScheme(.dark).previewLayout(.sizeThatFits)
    }
}
