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

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private struct Benefit: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { symbol }
    }

    private var benefits: [Benefit] {
        [
            Benefit(symbol: "lock.shield.fill", title: String(localized: "Private topics"),
                    detail: String(localized: "Encrypted on your device. Our server can't read them.")),
            Benefit(symbol: "laptopcomputer.and.iphone", title: String(localized: "On all your devices"),
                    detail: String(localized: "Sign in on your iPad or Mac and your topics are there.")),
            Benefit(symbol: "envelope.badge.fill", title: String(localized: "Invitations"),
                    detail: String(localized: "Your agents can send you a new topic. Join or dismiss it.")),
            Benefit(symbol: "key.fill", title: String(localized: "Keys for your agents"),
                    detail: String(localized: "Give each agent its own key, and revoke it anytime."))
        ]
    }

    /// At accessibility text sizes the buttons scroll with the text, so they never cover most of the sheet.
    private var buttonsScroll: Bool { dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AccountLockTile(size: 64)
                    .background(glow)
                    .padding(.bottom, 20)
                Text(String(localized: "Your own notif account"))
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 8)
                Text(String(localized: "It's free. Private topics only you can read."))
                    .font(.body)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 26)
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(benefits) { BenefitRow(symbol: $0.symbol, title: $0.title, detail: $0.detail) }
                }
                .padding(.bottom, 22)
                Text(String(localized: "No email needed. Everything you use now keeps working without an account."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if buttonsScroll {
                    buttons.padding(.top, 28)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 16)
        }
        .overlay(alignment: .topTrailing) { closeButton }
        .modifier(PinnedButtons(pinned: !buttonsScroll) { buttons })
        .modifier(SheetChrome())
    }

    /// Light gathering behind the tile and fading out before the title.
    private var glow: some View {
        RadialGradient(stops: [
            .init(color: AccountLockTile.emeraldTop.opacity(colorScheme == .dark ? 0.2 : 0.34), location: 0),
            .init(color: AccountLockTile.emeraldTop.opacity(colorScheme == .dark ? 0.08 : 0.13), location: 0.45),
            .init(color: AccountLockTile.emeraldTop.opacity(0), location: 1)
        ], center: .center, startRadius: 0, endRadius: 180)
            .frame(width: 360, height: 360)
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
        .hoverEffect(.highlight)
        .help(String(localized: "Close"))
        .accessibilityLabel(String(localized: "Close"))
        .accessibilityIdentifier("account-intro-close")
        // The circle's top sits on the tile's top edge.
        .padding(.top, 17)
        .padding(.trailing, 14)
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
            Button(action: onNotNow) {
                Text(String(localized: "Not now"))
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(InboxColor.ink)
            .hoverEffect(.highlight)
            .accessibilityIdentifier("account-intro-not-now")
        }
    }
}

/// One benefit: an emerald symbol in a soft tile, a bold label and a grey qualifier. VoiceOver reads it as one line.
private struct BenefitRow: View {
    let symbol: String
    let title: String
    let detail: String
    @ScaledMetric(relativeTo: .body) private var box: CGFloat = 30

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: box * 0.56, weight: .semibold))
                .foregroundColor(InboxColor.ink)
                .frame(width: box, height: box)
                .background(RoundedRectangle(cornerRadius: box * 0.3, style: .continuous)
                    .fill(InboxColor.ink.opacity(0.13)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.subheadline).foregroundColor(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(title). \(detail)"))
    }
}

/// The three buttons pinned to the bottom safe area, or nothing when they scroll with the text.
private struct PinnedButtons<Buttons: View>: ViewModifier {
    let pinned: Bool
    let buttons: Buttons

    init(pinned: Bool, @ViewBuilder _ buttons: () -> Buttons) {
        self.pinned = pinned
        self.buttons = buttons()
    }

    func body(content: Content) -> some View {
        if pinned {
            content.modifier(BottomBar {
                buttons.padding(.horizontal, 28).padding(.bottom, 8)
            })
        } else {
            content
        }
    }
}

/// iPhone: the large detent with its grabber. iPad and the Mac present a form sheet on their own.
private struct SheetChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.large])
                .presentationDragIndicator(UIDevice.current.userInterfaceIdiom == .phone ? .visible : .hidden)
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
        case .signedIn(let name): return String(localized: "Signed in as \(name)")
        }
    }
}

struct AccountBadge: View {
    let state: AccountBadgeState

    var body: some View {
        if let initial = state.initial {
            Text(initial)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundColor(.white)
                .frame(width: 25, height: 25)
                .background(Circle().fill(LinearGradient(colors: [AccountLockTile.emeraldTop, AccountLockTile.emeraldBottom],
                                                         startPoint: .top, endPoint: .bottom)))
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
        } else {
            Image(systemName: "person.crop.circle")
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
