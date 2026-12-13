// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// How hard a typed password is to guess, as a rough hint. Generated passwords skip this: they carry
/// 144 random bits, which is what makes PBKDF2's modest iteration count irrelevant.
enum TopicPasswordStrength: Equatable {
    case weak, fair, good, strong

    /// Estimated bits: length × log2(size of the character classes used). Deliberately simple; it is a
    /// nudge toward "Generate", not a guarantee.
    static func estimateBits(_ password: String) -> Double {
        guard !password.isEmpty else { return 0 }
        var pool = 0
        let scalars = password.unicodeScalars
        if scalars.contains(where: { CharacterSet.lowercaseLetters.contains($0) && $0.isASCII }) { pool += 26 }
        if scalars.contains(where: { CharacterSet.uppercaseLetters.contains($0) && $0.isASCII }) { pool += 26 }
        if scalars.contains(where: { CharacterSet.decimalDigits.contains($0) && $0.isASCII }) { pool += 10 }
        if scalars.contains(where: { $0.isASCII && !CharacterSet.alphanumerics.contains($0) }) { pool += 33 }
        if scalars.contains(where: { !$0.isASCII }) { pool += 100 }
        return Double(password.count) * log2(Double(max(pool, 2)))
    }

    init(_ password: String) {
        let bits = Self.estimateBits(password)
        switch bits {
        case ..<50: self = .weak
        case ..<70: self = .fair
        case ..<100: self = .good
        default: self = .strong
        }
    }

    var hint: String {
        switch self {
        case .weak: return String(localized: "Weak: easy to guess for someone who copies the encrypted messages. Use Generate, or a much longer password.")
        case .fair: return String(localized: "Fair. A longer password, or Generate, is safer.")
        case .good: return String(localized: "Good.")
        case .strong: return String(localized: "Strong.")
        }
    }
}

/// Copies a secret so it stays on this device (no Universal Clipboard) and clears itself.
enum SecretPasteboard {
    static let lifetime: TimeInterval = 120

    static func options(now: Date = Date()) -> [UIPasteboard.OptionsKey: Any] {
        [.localOnly: true, .expirationDate: now.addingTimeInterval(lifetime)]
    }

    static func copy(_ text: String, to pasteboard: UIPasteboard = .general) {
        pasteboard.setItems([["public.utf8-plain-text": text]], options: options())
    }
}

/// Topic settings → End-to-end encryption: set, show, copy, change or remove a topic's password.
struct TopicEncryptionView: View {
    @EnvironmentObject private var store: Store
    @Environment(\.sizeCategory) private var sizeCategory
    @ObservedObject var subscription: Subscription

    @State private var currentPassword: String?
    /// Encryption is on, but the password can't be read on this device right now.
    @State private var passwordUnreadable = false
    @State private var draft = ""
    /// The last generated password; the strength hint is skipped while the draft still equals it.
    @State private var generatedPassword: String?
    @State private var isEditing = false
    @State private var revealPassword = false
    @State private var confirmRemove = false
    @State private var status: String?
    @State private var didLoad = false

    private var trimmedDraft: String { TopicEncryption.normalizedPassword(draft) }
    private var draftIsGenerated: Bool { generatedPassword != nil && draft == generatedPassword }
    /// The account's vault puts a private topic's password back at every refresh, so this page can't change it.
    private var keptInAccount: Bool { subscription.isPrivateInAccount && !subscription.keepsKeyOnThisDevice }
    private var typing: Bool { isEditing || (currentPassword == nil && !(keptInAccount && passwordUnreadable)) }

    var body: some View {
        Form {
            Section {
                if let currentPassword, !isEditing {
                    on(currentPassword)
                } else {
                    if passwordUnreadable && !isEditing { unreadable }
                    if typing { passwordField }
                }
                if let status {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
            } footer: {
                Text(keptInAccount
                     ? String(localized: "This topic is private. Its password is kept in your notif account, so your other devices have it too.")
                     : String(localized: "Messages are encrypted before they're sent, so the server, Google and Apple can't read them. Senders need the same password. It's only on this device and isn't backed up."))
            }
            Section {
                if let currentPassword, !isEditing {
                    NavigationLink(String(localized: "Set up the sender")) {
                        TopicEncryptionHelpView(subscription: subscription, password: currentPassword)
                    }
                    .accessibilityIdentifier("encryption-sender")
                }
                LinkRow(title: String(localized: "How encryption works"), detail: "",
                        url: Config.supportUrl + "#end-to-end-encrypted-topics")
            }
        }
        .navigationTitle(String(localized: "Encryption"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isEditing)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if isEditing {
                    Button(String(localized: "Cancel")) {
                        isEditing = false
                        draft = ""
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if typing {
                    Button(action: save) { ConfirmLabel(title: String(localized: "Save")) }
                        .confirmLook()
                        .disabled(trimmedDraft.isEmpty)
                        .accessibilityIdentifier("encryption-save")
                }
            }
        }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            switch store.encryptionPasswordState(for: subscription) {
            case .off: currentPassword = nil
            case .on(let password): currentPassword = password
            case .unreadable: passwordUnreadable = true
            }
        }
    }

    @ViewBuilder private func on(_ password: String) -> some View {
        Label(String(localized: "On for this topic"), systemImage: "lock.fill")
        HStack {
            Text(revealPassword ? password : String(repeating: "•", count: 12))
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityLabel(revealPassword ? password : String(localized: "Password hidden"))
            Spacer()
            Button(revealPassword ? String(localized: "Hide") : String(localized: "Show")) { revealPassword.toggle() }
                .buttonStyle(.borderless)
        }
        Button(String(localized: "Copy password")) {
            SecretPasteboard.copy(password)
            status = String(localized: "Password copied. It stays on this device and clears in 2 minutes.")
        }
        if !keptInAccount {
            Button(String(localized: "Change password")) {
                draft = ""
                generatedPassword = nil
                status = nil
                isEditing = true
            }
            removeButton
        }
    }

    @ViewBuilder private var unreadable: some View {
        Label(String(localized: "On, but the password can't be read right now"), systemImage: "lock.trianglebadge.exclamationmark")
        if !keptInAccount {
            Text(String(localized: "Encrypted messages stay locked and plain ones are marked \"Not encrypted\". If this persists after unlocking your device, set the password again or remove it."))
                .font(.footnote)
                .foregroundColor(.secondary)
            removeButton
        }
    }

    private var removeButton: some View {
        Button(String(localized: "Remove password"), role: .destructive) { confirmRemove = true }
            .modifier(RemovePasswordConfirmation(isPresented: $confirmRemove, remove: removePassword))
    }

    @ViewBuilder private var passwordField: some View {
        let field = TextField(String(localized: "Password"), text: $draft)
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .accessibilityIdentifier("encryption-password")
        let generate = Button(String(localized: "Generate")) {
            let generated = TopicEncryption.generatePassword()
            generatedPassword = generated
            draft = generated
        }
        .accessibilityIdentifier("encryption-generate")
        if sizeCategory.isAccessibilityCategory {
            field
            generate
        } else {
            HStack { field; generate.buttonStyle(.borderless) }
        }
        if !trimmedDraft.isEmpty, !draftIsGenerated, TopicPasswordStrength(trimmedDraft) != .strong {
            Text(TopicPasswordStrength(trimmedDraft).hint)
                .font(.footnote)
                .foregroundColor(TopicPasswordStrength(trimmedDraft) == .weak ? InboxColor.warning : .secondary)
        }
        if !trimmedDraft.isEmpty, trimmedDraft != draft {
            Text(String(localized: "Spaces at the start and end are removed."))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private func removePassword() {
        if store.removeEncryptionPassword(for: subscription) {
            currentPassword = nil
            passwordUnreadable = false
            revealPassword = false
            status = String(localized: "Password removed.")
        } else {
            status = String(localized: "Could not remove the password. Encryption is still on.")
        }
    }

    private func save() {
        let password = trimmedDraft
        guard let opened = store.setEncryptionPassword(password, for: subscription) else {
            status = String(localized: "Could not save the password. Nothing was changed.")
            return
        }
        currentPassword = password
        passwordUnreadable = false
        revealPassword = draftIsGenerated
        isEditing = false
        draft = ""
        status = opened > 0 ? String(localized: "Encryption on. \(opened) earlier encrypted messages unlocked.") : nil
    }
}

extension Subscription {
    /// A topic that belongs to the notif account signed in on this device.
    var isPrivateInAccount: Bool {
        guard let baseUrl, let topic else { return false }
        return AccountRecords.shared.record(baseURL: baseUrl)?.privateTopics?.contains(topic) == true
    }

    /// The account's server has no vault, so a private topic's key never leaves this device.
    @MainActor var keepsKeyOnThisDevice: Bool {
        AccountCenter.shared.sessions[normalizeBaseUrl(baseUrl ?? "")]?.vaultState == .unsupported
    }
}

/// "Remove password?" as a confirmation dialog anchored to the Remove password button that opened it,
/// like the app's other destructive confirmations.
private struct RemovePasswordConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    let remove: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(String(localized: "Remove password?"), isPresented: $isPresented,
                                   titleVisibility: .visible) {
            Button(String(localized: "Remove"), role: .destructive, action: remove)
        } message: {
            Text(String(localized: "Messages you already received stay readable. New encrypted messages will show as \"Encrypted message\" until you set the password again."))
        }
    }
}

/// What to run on the sending side for this topic. The password is left out unless the user explicitly inserts it.
struct TopicEncryptionHelpView: View {
    @EnvironmentObject private var store: Store
    @ObservedObject var subscription: Subscription
    let password: String

    /// `ntf` first: it needs no packages and reads answers too.
    private enum Language: String, CaseIterable, Identifiable {
        case ntf
        case node = "Node.js"
        case python = "Python"
        var id: String { rawValue }
    }

    @State private var language: Language = .ntf
    @State private var includePassword = false
    @State private var copied = false

    private var needsToken: Bool {
        PublishCommand.Auth.saved(baseUrl: subscription.baseUrl ?? "", topic: subscription.topicName(), store: store).needsLogin
    }

    private var snippet: String {
        let pw = includePassword ? password : nil
        let url = subscription.urlString()
        switch language {
        case .ntf:
            return TopicEncryptionSnippets.ntf(server: HostedServer.publicURL(subscription.baseUrl ?? ""),
                                               topic: subscription.topicName(), password: pw, needsToken: needsToken)
        case .node: return TopicEncryptionSnippets.node(topicUrl: url, password: pw, needsToken: needsToken)
        case .python: return TopicEncryptionSnippets.python(topicUrl: url, password: pw, needsToken: needsToken)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(String(localized: "The sender encrypts each message with this topic's password. Messages sent without it still arrive, marked \"Not encrypted\"."))
                if needsToken {
                    Text(subscription.isPrivateInAccount
                         ? String(localized: "A private topic also needs an agent key. Make one on your account page.")
                         : String(localized: "This server also needs an access token."))
                }

                Picker(String(localized: "Language"), selection: $language) {
                    ForEach(Language.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                Toggle(String(localized: "Put the password in the snippet"), isOn: $includePassword)
                    .brandSwitchStyle()

                Text(verbatim: snippet)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.gray.opacity(0.12))
                    .cornerRadius(8)
                    .accessibilityIdentifier("encryption-snippet")
            }
            .padding()
        }
        // Keep Copy snippet reachable without scrolling past the full wrapped code block (which
        // grows past 7,000 pt at AX5 on iPhone SE) while leaving the snippet fully visible above it.
        .modifier(BottomBar {
            Button {
                if includePassword {
                    SecretPasteboard.copy(snippet)
                } else {
                    UIPasteboard.general.string = snippet
                }
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Text(copied ? String(localized: "Copied") : String(localized: "Copy snippet"))
                    .frame(maxWidth: .infinity)
            }
            .brandProminentButton()
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        })
        .navigationTitle(String(localized: "Set up the sender"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
