// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The account sheets' frame, in the intro sheet's language: Back and Close in a row of their own, the hero on the
/// content's left edge below them, a rounded title, one line of why, the content, and the buttons pinned to the bottom.
/// Every fact a screen needs lives in its subtitle, a label, a value or a list item; there is no caption component.
struct AccountScreen<Hero: View, Content: View, Buttons: View>: View {
    let title: String
    let subtitle: String?
    /// What VoiceOver reads for the subtitle when the drawn text differs (a breakable username).
    var subtitleLabel: String?
    var onBack: (() -> Void)?
    var onClose: (() -> Void)?
    /// A finished task (password changed, account ready): the hero and title sit centred, Apple's completion grammar.
    var centered = false
    let hero: Hero
    let content: Content
    let buttons: Buttons

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let short = UIScreen.main.bounds.height < 700

    init(title: String, subtitle: String? = nil, subtitleLabel: String? = nil,
         onBack: (() -> Void)? = nil, onClose: (() -> Void)? = nil,
         centered: Bool = false,
         @ViewBuilder hero: () -> Hero, @ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> Buttons) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleLabel = subtitleLabel
        self.onBack = onBack
        self.onClose = onClose
        self.centered = centered
        self.hero = hero()
        self.content = content()
        self.buttons = buttons()
    }

    private var accessibilitySize: Bool { dynamicTypeSize.isAccessibilitySize }
    /// Room under the last field while the keyboard is up, so it can scroll clear of the pinned buttons.
    @State private var keyboardUp = false
    private var alignment: HorizontalAlignment { centered ? .center : .leading }
    private var textAlignment: TextAlignment { centered ? .center : .leading }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: alignment, spacing: 0) {
                HStack {
                    if let onBack {
                        CircleIconButton(symbol: "chevron.left", label: String(localized: "Back"), action: onBack)
                            .accessibilityIdentifier("account-back")
                    }
                    // Beside Back it keeps the right, so the two don't read as a pair.
                    if onBack != nil { Spacer(minLength: 0) }
                    if let onClose {
                        CircleIconButton(symbol: "xmark", label: String(localized: "Close"), action: onClose)
                            .accessibilityIdentifier("account-close")
                    }
                    if onBack == nil { Spacer(minLength: 0) }
                }
                .padding(.horizontal, -7)
                .frame(height: 44)
                .padding(.bottom, centered ? 12 : 2)
                hero.padding(.bottom, short ? 14 : 18)
                Text(title)
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .multilineTextAlignment(textAlignment)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 6)
                if let subtitle {
                    Text(subtitle)
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(subtitleLabel ?? subtitle)
                }
                content.padding(.top, short ? 18 : 24)
                if accessibilitySize {
                    buttons.padding(.top, 24)
                }
            }
            .frame(maxWidth: AccountIntroSheet.maxContentWidth, alignment: centered ? .center : .leading)
            // The column sits in the middle of a wider sheet (iPad, Mac), so both margins match.
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.top, short ? 4 : 10)
            .padding(.bottom, keyboardUp && !accessibilitySize ? 96 : 16)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        // The keyboard's own scroll clears the keyboard but not the pinned buttons above it; a focused field
        // asks to sit mid-screen instead.
        .environment(\.accountScrollTo, AccountScrollTo { id in
            // Again once the AutoFill bar has grown the keyboard.
            for delay in [0.35, 0.9] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        })
        }
        .modifier(PinnedButtons(pinned: !accessibilitySize) {
            buttons.frame(maxWidth: AccountIntroSheet.maxContentWidth).frame(maxWidth: .infinity)
        })
        .modifier(SheetChrome())
    }
}

/// The hero every flow screen shares: the intro sheet's glass tile one size down, with the screen's mark cut in.
struct AccountHero: View {
    var mark: AccountLockTile.Mark = .lock
    var size: CGFloat = 72
    var animated = false

    var body: some View {
        AccountLockTile(size: size, animated: animated, mark: mark)
    }
}

/// The intro sheet's 30 pt grey circle in a 44 pt target.
struct CircleIconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.secondary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color(uiColor: .tertiarySystemFill)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .closeButtonHover()
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Scrolls an account screen to one of its fields (by identifier). Set by `AccountScreen`.
struct AccountScrollTo {
    let action: (String) -> Void
}

private struct AccountScrollToKey: EnvironmentKey {
    static let defaultValue: AccountScrollTo? = nil
}

extension EnvironmentValues {
    var accountScrollTo: AccountScrollTo? {
        get { self[AccountScrollToKey.self] }
        set { self[AccountScrollToKey.self] = newValue }
    }
}

/// A labelled text field on a soft fill, the way the system's own account forms draw them.
struct AccountField: View {
    enum Kind { case username, newPassword, password, code, plain }

    let label: String
    @Binding var text: String
    var kind: Kind = .plain
    var prompt: String?
    var identifier: String
    var onFocus: (Bool) -> Void = { _ in }
    @FocusState private var focused: Bool
    @Environment(\.accountScrollTo) private var scrollTo

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.subheadline.weight(.semibold)).foregroundColor(.secondary)
            field
                .focused($focused)
                .font(kind == .code ? .system(.body, design: .monospaced) : .body)
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .secondarySystemFill)))
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier)
        }
        .id(identifier)
        .onChange(of: focused) {
            if $0 { scrollTo?.action(identifier) }
            onFocus($0)
        }
    }

    @ViewBuilder private var field: some View {
        switch kind {
        case .password, .newPassword:
            SecureField(prompt ?? "", text: $text)
                .textContentType(kind == .newPassword ? .newPassword : .password)
        case .username:
            TextField(prompt ?? "", text: $text)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .keyboardType(.asciiCapable)
        case .code:
            TextField(prompt ?? RecoveryCodeFormat.placeholder, text: Binding(
                get: { text },
                set: { text = RecoveryCodeFormat.typed($0) }
            ))
                .textInputAutocapitalization(.characters)
                .disableAutocorrection(true)
                .keyboardType(.asciiCapable)
        case .plain:
            TextField(prompt ?? "", text: $text)
        }
    }
}

/// A new password, typed twice, with what's wrong with it underneath (`AccountFormRules.passwordNote`).
struct NewPasswordFields: View {
    let label: String
    let confirmLabel: String
    @Binding var password: String
    @Binding var confirm: String
    /// The form's prefix: its fields are "<prefix>-password" and "<prefix>-confirm".
    let identifier: String
    var passwordIdentifier: String?
    @State private var typing: AccountFormRules.PasswordField?

    private var note: AccountFormRules.PasswordNote? {
        AccountFormRules.passwordNote(password, confirm: confirm, typing: typing)
    }

    var body: some View {
        AccountField(label: label, text: $password, kind: .newPassword,
                     identifier: passwordIdentifier ?? "\(identifier)-password", onFocus: { focus(.password, $0) })
        AccountField(label: confirmLabel, text: $confirm, kind: .newPassword,
                     identifier: "\(identifier)-confirm", onFocus: { focus(.confirm, $0) })
        Group {
            switch note {
            case .hint(let text):
                Text(text).foregroundColor(.secondary)
            case .error(let text):
                Label(text, systemImage: "exclamationmark.circle.fill").foregroundColor(InboxColor.error)
                    .onAppear { UIAccessibility.post(notification: .announcement, argument: text) }
                    .id(text) // Another mistake is announced too.
            case nil:
                EmptyView()
            }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("\(identifier)-note")
    }

    /// One field can gain the focus before the other reports losing it.
    private func focus(_ field: AccountFormRules.PasswordField, _ focused: Bool) {
        if focused { typing = field } else if typing == field { typing = nil }
    }
}

extension View {
    /// Return in any of the form's fields presses its main button, when that button could be pressed. Not for
    /// forms with something left to choose below the field (a key's expiry) or with no way back (delete).
    func returnSubmits(when ready: Bool, _ action: @escaping () -> Void) -> some View {
        onSubmit { if ready { action() } }
    }
}

/// How a recovery code looks: 25 Crockford base32 characters in five groups of five.
enum RecoveryCodeFormat {
    static let groupLength = 5
    static let length = VaultCrypto.recoveryCodeLength
    static var placeholder: String {
        Array(repeating: String(repeating: "X", count: groupLength), count: length / groupLength).joined(separator: "-")
    }

    /// What the field shows as someone types or pastes: the engine's reading of it (upper case, O as 0, I and L
    /// as 1), only characters a code can hold, a dash every five, no longer than a whole code.
    static func typed(_ value: String) -> String {
        let characters = VaultCrypto.normalizeRecoveryCode(value).filter { VaultCrypto.recoveryCodeAlphabet.contains($0) }.prefix(length)
        return stride(from: 0, to: characters.count, by: groupLength).map { start -> String in
            let from = characters.index(characters.startIndex, offsetBy: start)
            let to = characters.index(from, offsetBy: groupLength, limitedBy: characters.endIndex) ?? characters.endIndex
            return String(characters[from..<to])
        }.joined(separator: "-")
    }

    /// The groups to show on the card, whatever the code's dashes.
    static func groups(_ code: String) -> [String] { typed(code).components(separatedBy: "-") }
}

/// A label and its value on one line, the way the Expires and Access facts of a key read.
struct AccountValueRow: View {
    let label: String
    let value: String
    var symbol: String?
    /// Colours only the symbol; the value stays in the primary text colour.
    var symbolTint: Color = .primary
    var identifier: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline.weight(.semibold)).foregroundColor(.secondary)
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).foregroundColor(symbolTint) }
                Text(value).font(.body).foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier ?? "")
    }
}

/// An error under a form, in words; VoiceOver hears it as soon as it appears.
struct AccountErrorBanner: View {
    let message: String
    @Environment(\.accountScrollTo) private var scrollTo

    /// The forms set the error to nil before each try, so every refusal appears afresh: it scrolls itself
    /// into view above the keyboard and the pinned buttons (device gate 12-12, F1) and VoiceOver reads it.
    private func reveal(_ text: String) {
        scrollTo?.action("account-error")
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    var body: some View {
        Label {
            Text(message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill")
        }
        .font(.subheadline)
        .foregroundColor(InboxColor.error)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .systemRed).opacity(0.1)))
        .accessibilityIdentifier("account-error")
        .id("account-error")
        .onAppear { reveal(message) }
        .onChange(of: message) { reveal($0) }
    }
}

/// Puts a secret on the clipboard for five minutes, then the system clears it.
enum SecretClipboard {
    static func copy(_ value: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: value]],
                                      options: [.expirationDate: Date().addingTimeInterval(300)])
    }
}

/// A secret shown once: large monospaced groups on a tinted card, with Copy and Save beside it.
/// Recovery codes show their five groups of five. An agent key has no dashes, so it shows in groups of eight:
/// text wrapping would hyphenate it, and a hyphen in a key reads as part of it.
struct SecretCard: View {
    struct CopyOption {
        let title: String
        let value: String
    }

    let secret: String
    let shareText: String
    var grouped = true
    var copyIdentifier = "secret-copy"
    /// A second way to copy, behind the Copy button's menu (an agent key as `NTF_TOKEN=…`).
    var alternateCopy: CopyOption?
    @State private var copied = false
    @State private var share: ShareRequest?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var groups: [String] {
        if grouped { return RecoveryCodeFormat.groups(secret) }
        return stride(from: 0, to: secret.count, by: 8).map { start in
            let from = secret.index(secret.startIndex, offsetBy: start)
            return String(secret[from..<(secret.index(from, offsetBy: 8, limitedBy: secret.endIndex) ?? secret.endIndex)])
        }
    }

    private var columnCount: Int {
        if grouped { return 1 }
        return dynamicTypeSize.isAccessibilitySize ? 1 : 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                if grouped && !dynamicTypeSize.isAccessibilitySize {
                    // Two rows, three groups then two, large enough to copy onto paper.
                    VStack(alignment: .leading, spacing: 8) {
                        Text(groups.prefix(3).joined(separator: " ")).lineLimit(1).minimumScaleFactor(0.7)
                        Text(groups.dropFirst(3).joined(separator: " ")).lineLimit(1).minimumScaleFactor(0.7)
                    }
                } else {
                    let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: columnCount)
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                            Text(group).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                }
            }
            .font(.system(.title2, design: .monospaced).weight(.semibold))
            .foregroundColor(.primary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(secret.filter { $0 != "-" }.map { String($0) }.joined(separator: " "))
            .accessibilityIdentifier("secret-value")

            // Side by side, or one under the other at accessibility sizes so neither label breaks per letter.
            let actions = Group {
                copyButton
                Button {
                    share = ShareRequest(items: [shareText])
                } label: {
                    Label(String(localized: "Save…"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                }
                .answerButtonStyle(.secondary)
                .accessibilityIdentifier("secret-save")
                .shareSheet($share)
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) { actions }
            } else {
                HStack(spacing: 10) { actions }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(AccountLockTile.emeraldTop.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(AccountLockTile.emeraldBottom.opacity(0.45), lineWidth: 1)
        )
    }

    private var copyLabel: some View {
        Label(copied ? String(localized: "Copied") : String(localized: "Copy"),
              systemImage: copied ? "checkmark" : "doc.on.doc")
            .frame(maxWidth: .infinity)
    }

    /// Tap copies the secret. With a second form, touch and hold (right-click on a Mac) offers both.
    private var copyButton: some View {
        Button { copy(secret) } label: { copyLabel }
            .answerButtonStyle(.secondary)
            .accessibilityIdentifier(copyIdentifier)
            .contextMenu {
                if let alternateCopy {
                    Button { copy(secret) } label: { Label(String(localized: "Copy key"), systemImage: "doc.on.doc") }
                    Button { copy(alternateCopy.value) } label: { Label(alternateCopy.title, systemImage: "terminal") }
                }
            }
    }

    private func copy(_ value: String) {
        SecretClipboard.copy(value)
        withAnimation { copied = true }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withAnimation { copied = false } }
    }
}

/// "I've saved it": a checkbox the Done button waits for. Done stays tappable; tapping it first pulses this box
/// with a warning tap and moves VoiceOver here (`nudge`), which says what's needed without a sentence.
struct SavedCheck: View {
    let label: String
    @Binding var isOn: Bool
    /// Bump to pulse the box.
    var nudge: Int = 0
    @AccessibilityFocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Button { isOn.toggle() } label: {
            AdaptiveRow {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isOn ? InboxColor.ink : (pulsing ? Color(uiColor: .systemOrange) : .secondary))
                    .scaleEffect(pulsing ? 1.12 : 1)
            } text: {
                Text(label).font(.body).foregroundColor(.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textButtonHover()
        // VoiceOver hears a switch with its state ("on"/"off"), not a button that is sometimes selected.
        .accessibilityRepresentation { Toggle(label, isOn: $isOn) }
        .accessibilityFocused($focused)
        .accessibilityIdentifier("secret-saved-check")
        .onChange(of: nudge) { _ in
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            focused = true
            if reduceMotion {
                pulsing = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { pulsing = false }
            } else {
                withAnimation(.spring(response: 0.18, dampingFraction: 0.5)) { pulsing = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { pulsing = false }
                }
            }
        }
    }
}

/// The primary button's face while a call is out: the label stays, a spinner sits beside it.
struct BusyLabel: View {
    let title: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            // The button is in its disabled (outlined) look while busy, so the spinner takes the label's colour.
            if busy { ProgressView() }
            Text(title)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A symbol beside its text, which stacks the symbol above the text at accessibility sizes so the words keep the
/// whole width instead of falling into a one-word-per-line ladder.
struct AdaptiveRow<Symbol: View, Text_: View>: View {
    let symbol: Symbol
    let text: Text_
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(@ViewBuilder symbol: () -> Symbol, @ViewBuilder text: () -> Text_) {
        self.symbol = symbol()
        self.text = text()
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                symbol
                text.fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                symbol.frame(width: 28)
                text.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }
}

/// A server address for display: hyphens that never break, so "my-host.example" can't wrap at the dash.
func unbrokenHost(_ host: String) -> String { host.replacingOccurrences(of: "-", with: "\u{2011}") }

/// A username for display: it may wrap between any two characters but never gains a hyphen it doesn't have
/// (device gate 12-12, F3: "notifgate1212a" drew as "notifga-te1212a" at the largest text size). Pair it with
/// an accessibility label carrying the plain name, so VoiceOver reads the name as one word.
func breakableName(_ name: String) -> String { name.map(String.init).joined(separator: "\u{200B}") }

/// A destructive confirmation anchored to the control that asked. At accessibility text sizes the anchored popover is
/// too narrow for its message, so it becomes a centred alert with the same title, message and buttons.
struct AnchoredConfirm: ViewModifier {
    let title: String
    let message: String
    let confirmTitle: String
    @Binding var isPresented: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            content.alert(title, isPresented: $isPresented) {
                buttons
            } message: {
                Text(message)
            }
        } else {
            content.confirmationDialog(title, isPresented: $isPresented, titleVisibility: .visible) {
                buttons
            } message: {
                Text(message)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button(confirmTitle, role: .destructive, action: action)
        Button(String(localized: "Cancel"), role: .cancel) {}
    }
}
