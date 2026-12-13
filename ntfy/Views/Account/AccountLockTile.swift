// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// The account's mark is the app icon itself with a lock where the spark was: the emerald field in the icon's corner
/// shape, the frosted glass bubble, and a padlock cut into the glass in deep emerald with the spark as its keyhole.
/// On appear the tile settles, the shackle drops into the body as the spark seats, and one faint glint crosses the
/// field under the glass, once. With Reduce Motion
/// it is simply there, closed. Decorative: VoiceOver skips it. Reused by the account page and the recovery-code screen.
/// The account screens draw other marks in the same glass (`mark`), so every screen's hero is one object.
struct AccountLockTile: View {
    /// What is cut into the glass. `.lock` is the account itself; the rest are SF Symbols in the same ink.
    enum Mark: Equatable {
        case lock, key, check, trash, bell, sparkles

        var symbol: String? {
            switch self {
            case .lock: return nil
            case .key: return "key.fill"
            case .check: return "checkmark"
            case .trash: return "trash.fill"
            case .bell: return "bell.fill"
            case .sparkles: return "sparkles"
            }
        }
    }

    var size: CGFloat = 88
    /// False draws the closed tile with no motion (a list row, a second appearance).
    var animated = true
    var mark: Mark = .lock

    /// The app icon's gradient (AppIcon.icon: #3EE0A0 to #0E9F6E).
    static let emeraldTop = Color(red: 0x3E / 255, green: 0xE0 / 255, blue: 0xA0 / 255)
    static let emeraldBottom = Color(red: 0x0E / 255, green: 0x9F / 255, blue: 0x6E / 255)
    /// The ink cut into the glass.
    static let emeraldDeep = Color(red: 0x05 / 255, green: 0x5C / 255, blue: 0x40 / 255)
    /// The icon's dark appearance: a near-black green field, glass glowing mint, ink almost black.
    static let darkFieldTop = Color(red: 0x0F / 255, green: 0x2A / 255, blue: 0x20 / 255)
    static let darkFieldBottom = Color(red: 0x06 / 255, green: 0x12 / 255, blue: 0x0D / 255)
    static let darkGlass = Color(red: 0x34 / 255, green: 0xD3 / 255, blue: 0x99 / 255)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var settled = false
    @State private var closed = false
    @State private var glint: CGFloat = 0
    @State private var played = false

    private var dark: Bool { colorScheme == .dark }

    /// Deleting keeps the material and changes the field: the system red, deepened toward the bottom.
    static let redTop = Color(red: 0xFF / 255, green: 0x5A / 255, blue: 0x4F / 255)
    static let redBottom = Color(red: 0xD7 / 255, green: 0x26 / 255, blue: 0x1E / 255)
    static let redDeep = Color(red: 0x7A / 255, green: 0x10 / 255, blue: 0x0B / 255)

    private var fieldColors: [Color] {
        if mark == .trash { return [Self.redTop, Self.redBottom] }
        return dark ? [Self.darkFieldTop, Self.darkFieldBottom] : [Self.emeraldTop, Self.emeraldBottom]
    }
    private var tileShape: RoundedRectangle {
        // Apple's icon squircle ratio, so the tile reads as a sibling of the home-screen icon.
        RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
    }

    var body: some View {
        ZStack {
            tileShape.fill(LinearGradient(colors: fieldColors, startPoint: .top, endPoint: .bottom))
            // Frost: light gathers at the upper left of the field.
            tileShape.fill(RadialGradient(colors: [.white.opacity(dark ? 0.08 : 0.22), .white.opacity(0)],
                                          center: UnitPoint(x: 0.25, y: 0.05), startRadius: 0, endRadius: size * 0.8))
            glintBand
            bubbleLock
            // The 1 px rim light, brightest along the top edge.
            tileShape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.35 : 0.7), .white.opacity(0.08),
                                                           .white.opacity(dark ? 0.12 : 0.25)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 1)
        }
        .frame(width: size, height: size)
        .compositingGroup()
        .shadow(color: mark == .trash ? Self.redBottom.opacity(dark ? 0.3 : 0.38)
                    : (dark ? Self.emeraldTop.opacity(0.22) : Self.emeraldBottom.opacity(0.38)),
                radius: size * 0.18, x: 0, y: size * 0.08)
        .scaleEffect(settled ? 1 : 0.85)
        .accessibilityHidden(true)
        .onAppear(perform: play)
    }

    // MARK: Glass

    /// The icon's frosted glass: translucent white over the emerald field (pale mint), mint over the dark field.
    private var glassFill: LinearGradient {
        dark && mark != .trash
            ? LinearGradient(colors: [Self.darkGlass.opacity(0.95), Self.darkGlass.opacity(0.78)],
                             startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [.white.opacity(0.78), .white.opacity(0.58)], startPoint: .top, endPoint: .bottom)
    }

    private var glassRim: LinearGradient {
        LinearGradient(colors: [.white.opacity(dark ? 0.55 : 0.9), .white.opacity(0.15)], startPoint: .top, endPoint: .bottom)
    }

    /// The ink cut into the glass, drawn solid and faded as one layer so the shackle legs don't darken the body.
    private var inkColor: Color {
        if mark == .trash { return Self.redDeep }
        return dark ? Self.darkFieldBottom : Self.emeraldDeep
    }
    private var inkOpacity: Double { dark ? 0.85 : 0.88 }

    /// The glass object's edge against the field: a crisp deep-emerald contact edge (light) or an emerald glow (dark).
    private func glassEdge<V: View>(_ view: V) -> some View {
        view
            .shadow(color: mark == .trash ? Self.redDeep.opacity(0.45)
                        : (dark ? Self.emeraldTop.opacity(0.55) : Self.emeraldDeep.opacity(0.45)),
                    radius: dark ? size * 0.09 : size * 0.012, x: 0, y: dark ? 0 : size * 0.012)
    }

    private func lockSilhouette(_ g: LockGeometry) -> some View {
        ZStack {
            LockShackle(geometry: g)
                .stroke(style: StrokeStyle(lineWidth: g.line, lineCap: .round))
                .offset(y: closed ? 0 : -g.lift)
            RoundedRectangle(cornerRadius: g.corner, style: .continuous)
                .frame(width: g.width, height: g.bodyHeight)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(width: g.width, height: g.frameHeight)
    }

    private func spark(width: CGFloat, color: Color? = nil) -> some View {
        SparkShape()
            .fill(color ?? inkColor)
            .frame(width: width, height: width * 336 / 300)
            .scaleEffect(closed ? 1 : 0.6)
            .rotationEffect(.degrees(closed ? 0 : 45))
    }

    // MARK: The icon's glass bubble with a lock cut into it, the spark as its keyhole

    private var bubbleLock: some View {
        let g = LockGeometry(width: size * 0.28)
        return ZStack {
            glassEdge(BubbleShape().fill(glassFill))
            BubbleShape().stroke(glassRim, lineWidth: 1)
            if let symbol = mark.symbol {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.26, weight: .bold))
                    .foregroundColor(inkColor)
                    .opacity(inkOpacity)
                    .scaleEffect(closed ? 1 : 0.6)
                    .position(x: size * 0.5, y: size * 0.47)
            } else {
                ZStack {
                    lockSilhouette(g).foregroundColor(inkColor)
                    spark(width: g.width * 0.36, color: .black)
                        .frame(height: g.bodyHeight)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
                .opacity(inkOpacity)
                .frame(width: g.width, height: g.frameHeight)
                .position(x: size * 0.5, y: size * 0.47)
            }
        }
        .frame(width: size, height: size)
    }

    // MARK: Motion

    /// One thin, faint band of light crossing the field under the glass, from the upper left to the lower right.
    private var glintBand: some View {
        LinearGradient(stops: [
            .init(color: .white.opacity(0), location: 0),
            .init(color: .white.opacity(dark ? 0.16 : 0.28), location: 0.5),
            .init(color: .white.opacity(0), location: 1)
        ], startPoint: .leading, endPoint: .trailing)
            .frame(width: size * 0.22, height: size * 2)
            .rotationEffect(.degrees(24))
            .offset(x: -size * 0.9 + glint * size * 1.8)
            .opacity(glint > 0 && glint < 1 ? 1 : 0)
            .frame(width: size, height: size)
            .clipShape(tileShape)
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
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { closed = true }
        }
        // The shackle seats about 0.2 s into its spring.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.7)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
            glint = 0.001
            withAnimation(.easeInOut(duration: 0.7)) { glint = 0.999 }
        }
    }
}

/// A padlock's proportions, all from the body's width. The frame reserves room above for the raised shackle.
struct LockGeometry {
    let width: CGFloat
    var bodyHeight: CGFloat { width * 0.76 }
    var corner: CGFloat { width * 0.18 }
    var radius: CGFloat { width * 0.29 }
    var line: CGFloat { width * 0.15 }
    /// How far the open shackle stands above its seat.
    var lift: CGFloat { width * 0.18 }
    /// Shackle arc centre above the body's top edge.
    var arcRise: CGFloat { width * 0.20 }
    var frameHeight: CGFloat { bodyHeight + arcRise + radius + line / 2 + lift }
}

/// The shackle's centre line: two legs into the body and a half circle over the top. Stroked by the caller.
struct LockShackle: Shape {
    let geometry: LockGeometry

    func path(in rect: CGRect) -> Path {
        let g = geometry
        let bodyTop = rect.maxY - g.bodyHeight
        let arcY = bodyTop - g.arcRise
        let legEnd = bodyTop + g.width * 0.06
        var p = Path()
        p.move(to: CGPoint(x: rect.midX - g.radius, y: legEnd))
        p.addLine(to: CGPoint(x: rect.midX - g.radius, y: arcY))
        // From 180° through 270° (straight up on screen) to 360°.
        p.addRelativeArc(center: CGPoint(x: rect.midX, y: arcY), radius: g.radius,
                         startAngle: .degrees(180), delta: .degrees(180))
        p.addLine(to: CGPoint(x: rect.midX + g.radius, y: legEnd))
        return p
    }
}

/// The app icon's four-point spark (AppIcon.icon/Assets/ink.svg), scaled to the rect.
struct SparkShape: Shape {
    func path(in r: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: r.minX + (x - 362) / 300 * r.width, y: r.minY + (y - 330) / 336 * r.height)
        }
        var p = Path()
        p.move(to: pt(512, 330))
        p.addCurve(to: pt(662, 498), control1: pt(530, 432), control2: pt(560, 462))
        p.addCurve(to: pt(512, 666), control1: pt(560, 534), control2: pt(530, 564))
        p.addCurve(to: pt(362, 498), control1: pt(494, 564), control2: pt(464, 534))
        p.addCurve(to: pt(512, 330), control1: pt(464, 462), control2: pt(494, 432))
        p.closeSubpath()
        return p
    }
}

/// The app icon's glass speech bubble (AppIcon.icon/Assets/glass.svg) in its 1024 frame, scaled to the rect.
struct BubbleShape: Shape {
    func path(in r: CGRect) -> Path {
        let s = min(r.width, r.height) / 1024
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * s, y: r.minY + y * s) }
        var p = Path()
        p.move(to: pt(324, 226))
        p.addLine(to: pt(700, 226))
        p.addCurve(to: pt(872, 394), control1: pt(809, 226), control2: pt(872, 287))
        p.addLine(to: pt(872, 601))
        p.addCurve(to: pt(700, 770), control1: pt(872, 709), control2: pt(809, 770))
        p.addLine(to: pt(410, 770))
        p.addLine(to: pt(224, 858))
        p.addLine(to: pt(250, 736))
        p.addCurve(to: pt(152, 594), control1: pt(187, 708), control2: pt(152, 662))
        p.addLine(to: pt(152, 402))
        p.addCurve(to: pt(324, 226), control1: pt(152, 290), control2: pt(213, 226))
        p.closeSubpath()
        return p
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
