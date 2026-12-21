// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// Introduces notif accounts (operator, 2026-12-11: "pitch accounts to users with an amazing graphic ... lock on
/// top left of the popup sheet introducing accounts"). Apple's feature-card grammar: the lock tile top-left, close
/// top-right, a left-aligned title, one line of why, four benefits and three peer choices.
struct AccountIntroSheet: View {
    let onCreate: () -> Void
    let onSignIn: () -> Void
    let onNotNow: () -> Void
    /// The Don't show again tick, for a sheet that opened by itself; nil when the person opened it.
    var dontShowAgain: Binding<Bool>? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// iPad and the Mac: a readable width for the text and buttons. The sheet itself is this plus the margins
    /// (`SheetChrome`), so nothing floats in a wider card (operator, 2026-12-21: "that weird horizontal padding").
    static let maxContentWidth: CGFloat = 480
    /// One margin on all four sides. An iPhone's top and bottom have the grabber and the home bar's own room.
    static let margin: CGFloat = onPhone ? 28 : 32
    static let onPhone = UIDevice.current.userInterfaceIdiom == .phone

    private struct Benefit: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    private var benefits: [Benefit] {
        [
            Benefit(symbol: "lock.shield.fill", title: String(localized: "Private topics"),
                    detail: String(localized: "Only for you and your agents.")),
            Benefit(symbol: Self.devicesSymbol, title: String(localized: "On all your devices"),
                    detail: String(localized: "The topics you follow, on any server.")),
            Benefit(symbol: "envelope.open.fill", title: String(localized: "Invitations"),
                    detail: String(localized: "Agents can invite you to new topics.")),
            Benefit(symbol: "key.fill", title: String(localized: "Keys for your agents"),
                    detail: String(localized: "One key per agent. Revoke any time."))
        ]
    }

    /// `macbook.and.iphone` arrived with iOS 16's symbols; iOS 15 gets the older laptop.
    private static let devicesSymbol = UIImage(systemName: "macbook.and.iphone") != nil
        ? "macbook.and.iphone" : "laptopcomputer.and.iphone"

    /// At accessibility text sizes the buttons scroll with the text, so they never cover most of the sheet.
    private var accessibilitySize: Bool { dynamicTypeSize.isAccessibilitySize }

    /// Short screens (iPhone SE, 667 pt) take the tighter step of the scale so all four rows clear the buttons.
    private let short = UIScreen.main.bounds.height < 700

    // One spacing scale: tile to title 20, title to subtitle 8, subtitle to rows 28, between rows 20
    // (16 / 8 / 20 / 14 on short screens).
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AccountLockTile(size: accessibilitySize || short ? 72 : 88)
                    .background(glow, alignment: .topLeading)
                    .padding(.bottom, short ? 16 : 20)
                Text(String(localized: "Your own notif account"))
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 8)
                Text(String(localized: "It's free. No email needed."))
                    .font(.body)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, short ? 20 : 28)
                VStack(alignment: .leading, spacing: short ? 14 : 20) {
                    ForEach(benefits) { BenefitRow(symbol: $0.symbol, title: $0.title, detail: $0.detail) }
                }
                if accessibilitySize {
                    buttons.padding(.top, 28)
                }
            }
            .frame(maxWidth: Self.maxContentWidth, alignment: .leading)
            // On the content column, so the X lines up with the buttons' right edge on iPad too.
            .overlay(alignment: .topTrailing) { closeButton }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Self.margin)
            .padding(.top, !Self.onPhone ? Self.margin : short ? 16 : 24)
            .padding(.bottom, 16)
        }
        .modifier(PinnedButtons(pinned: !accessibilitySize, endsInText: true) { buttons })
        .modifier(SheetChrome(fitsContent: true))
    }

    /// Light gathering at the tile's upper left and gone before the title.
    private var glow: some View {
        let strength: Double = colorScheme == .dark ? 0.5 : 1
        return RadialGradient(stops: [
            .init(color: AccountLockTile.emeraldTop.opacity(0.30 * strength), location: 0),
            .init(color: AccountLockTile.emeraldTop.opacity(0.10 * strength), location: 0.35),
            .init(color: AccountLockTile.emeraldTop.opacity(0), location: 0.75)
        ], center: UnitPoint(x: 0.35, y: 0.35), startRadius: 0, endRadius: 130)
            .frame(width: 260, height: 260)
            .offset(x: -40, y: -40)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var closeButton: some View {
        Button(action: onNotNow) {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.secondary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color(uiColor: .tertiarySystemFill)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .closeButtonHover()
        .help(String(localized: "Close"))
        .accessibilityLabel(String(localized: "Close"))
        .accessibilityIdentifier("account-intro-close")
        // The 30 pt circle's top sits on the tile's top edge and its right edge on the content edge, the same line
        // as the buttons' right edges.
        .padding(.top, -7)
        .padding(.trailing, -7)
    }

    private var buttons: some View {
        VStack(spacing: 10) {
            Button(action: onCreate) {
                Text(String(localized: "Create free account")).frame(maxWidth: .infinity)
            }
            .answerButtonStyle(.primary)
            .accessibilityIdentifier("account-intro-create")
            Button(action: onSignIn) {
                Text(String(localized: "Sign in")).frame(maxWidth: .infinity)
            }
            .answerButtonStyle(.secondary)
            .accessibilityIdentifier("account-intro-sign-in")
            VStack(spacing: 0) {
                if let dontShowAgain {
                    Toggle(String(localized: "Don't show again"), isOn: dontShowAgain)
                        .toggleStyle(CheckboxToggleStyle())
                        .accessibilityIdentifier("account-intro-dont-show")
                }
                Button(action: onNotNow) {
                    Text(String(localized: "Not now"))
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(InboxColor.ink)
                .textButtonHover()
                .accessibilityIdentifier("account-intro-not-now")
            }
        }
        .frame(maxWidth: Self.maxContentWidth)
        .frame(maxWidth: .infinity)
    }
}

/// One benefit: a bare emerald symbol, a bold label and a one-line qualifier. The symbol sits on the label's first
/// line; at accessibility sizes it moves above the text so the text keeps the full width. VoiceOver reads one line.
private struct BenefitRow: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The height of one line of semibold body text.
    @ScaledMetric(relativeTo: .body) private var firstLine: CGFloat = 22

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    icon.font(.system(size: 34))
                    text
                }
            } else {
                // The symbol is centred on the label's first line in a frame that line's height, so a tall
                // symbol (the key, the envelope) never makes its row taller and the four rows keep one rhythm.
                HStack(alignment: .top, spacing: 14) {
                    icon.font(.title2).frame(width: 32, height: firstLine)
                    text
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(title). \(detail)"))
    }

    private var icon: some View {
        Image(systemName: symbol)
            .foregroundStyle(InboxColor.ink)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.body.weight(.semibold))
            Text(detail).font(.subheadline).foregroundColor(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// iOS draws a toggle as a switch. This is a tick box with its label, centred over the sheet's last button; to
/// VoiceOver it stays a toggle.
struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.system(.title3).weight(configuration.isOn ? .semibold : .regular))
                    .foregroundColor(configuration.isOn ? InboxColor.ink : .secondary)
                configuration.label.font(.subheadline).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textButtonHover()
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// The three buttons pinned to the bottom safe area, or nothing when they scroll with the text.
struct PinnedButtons<Buttons: View>: ViewModifier {
    let pinned: Bool
    /// The last one is a text button, whose 44 pt target already leaves 11 pt under its words.
    let endsInText: Bool
    let buttons: Buttons

    init(pinned: Bool, endsInText: Bool = false, @ViewBuilder _ buttons: () -> Buttons) {
        self.pinned = pinned
        self.endsInText = endsInText
        self.buttons = buttons()
    }

    func body(content: Content) -> some View {
        if pinned {
            content.modifier(BottomBar {
                // An iPhone's home bar adds its own room below; an iPad's or the Mac's sheet ends right here.
                buttons.padding(.horizontal, AccountIntroSheet.margin)
                    .padding(.bottom, AccountIntroSheet.onPhone ? 8 : AccountIntroSheet.margin - (endsInText ? 11 : 0))
            })
        } else {
            content
        }
    }
}

/// iPhone: the large detent with its grabber. iPad and the Mac present a form sheet on their own.
struct SheetChrome: ViewModifier {
    /// iPad and the Mac, iOS 18 and later: the form sheet grows with its text, so large text doesn't push the last
    /// rows behind the buttons. Off for the account's steps, which would change height from one to the next.
    var fitsContent = false
    /// The intro and the sign-up steps: one column, so the form sheet is as wide as the column and its margins. Off for
    /// the account page, a list that keeps the system's form width.
    var fitsColumn = true

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            if #available(iOS 18.0, *) {
                // The system's own form width differs between systems (about 620 pt on macOS 27).
                content
                    .frame(idealWidth: fitsColumn ? AccountIntroSheet.maxContentWidth + 2 * AccountIntroSheet.margin : nil,
                           maxWidth: .infinity)
                    .presentationDetents([.large])
                    .presentationDragIndicator(UIDevice.current.userInterfaceIdiom == .phone ? .visible : .hidden)
                    .presentationSizing(.form.fitted(horizontal: fitsColumn, vertical: fitsContent))
            } else {
                content
                    .presentationDetents([.large])
                    .presentationDragIndicator(UIDevice.current.userInterfaceIdiom == .phone ? .visible : .hidden)
            }
        } else {
            content
        }
    }
}

/// The account button on the leading side of the Inbox and Topics bars. Signed out, a person in the accent
/// colour; signed in, the name's initial in an emerald circle.
struct AccountToolbarButton: View {
    @ObservedObject private var intro = AccountIntro.shared

    var body: some View {
        if AccountIntro.isAvailable {
            Button(action: intro.accountButtonTapped) {
                // Both states are an Image, so iOS 26 gives them the same circular glass as the + button.
                // A Text (or a Label with a custom icon view) gets the wider text capsule.
                AccountBadge(state: intro.badge)
            }
            .help(String(localized: "Account"))
            .accessibilityLabel(String(localized: "Account"))
            .accessibilityValue(accessibilityValue)
            .accessibilityIdentifier("toolbar-account")
            .accessibilityShowsLargeContentViewer()
            .hoverEffect(.automatic)
        }
    }

    private var accessibilityValue: String {
        switch intro.badge {
        case .signedOut: return String(localized: "Signed out")
        case .signedIn(let name):
            if intro.needsSignIn { return String(localized: "\(name) needs to sign in again on this device") }
            return String(localized: "Signed in as \(name)")
        }
    }
}

struct AccountBadge: View {
    let state: AccountBadgeState
    @Environment(\.displayScale) private var displayScale

    /// The deep end of the brand gradient: white text stays at or above 4.5:1 (#078560 is 4.6:1, #04694B 6.7:1).
    /// White on the icon's bright #3EE0A0 is 1.7:1 and is never used for text.
    static let top = UIColor(red: 0x07 / 255, green: 0x85 / 255, blue: 0x60 / 255, alpha: 1)
    static let bottom = UIColor(red: 0x04 / 255, green: 0x69 / 255, blue: 0x4B / 255, alpha: 1)

    var body: some View {
        if let initial = state.initial {
            Image(uiImage: Self.avatar(initial, scale: displayScale)).renderingMode(.original)
        } else {
            Image(systemName: "person.crop.circle")
        }
    }

    /// The signed-in avatar drawn as a bitmap: a 28 pt emerald circle with the initial in 15 pt heavy SF Rounded.
    static func avatar(_ initial: String, scale: CGFloat, side: CGFloat = 28) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            let cg = context.cgContext
            cg.addEllipse(in: rect)
            cg.clip()
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])!
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])
            var font = UIFont.systemFont(ofSize: 15, weight: .heavy)
            if let rounded = font.fontDescriptor.withDesign(.rounded) { font = UIFont(descriptor: rounded, size: 15) }
            let text = NSAttributedString(string: initial, attributes: [.font: font, .foregroundColor: UIColor.white])
            let size = text.size()
            text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
        }
    }
}

struct AccountIntroSheet_Previews: PreviewProvider {
    static var previews: some View {
        Color.clear.sheet(isPresented: .constant(true)) {
            AccountIntroSheet(onCreate: {}, onSignIn: {}, onNotNow: {})
        }
    }
}
