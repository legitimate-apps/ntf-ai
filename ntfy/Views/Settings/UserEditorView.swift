//
//  UserEditorView.swift
//  ntfy
//
//  Created by Alek Michelson on 4/10/26.
//
// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.

import SwiftUI

func passwordForUserEdit(enteredPassword: String, storedPassword: String?, isNewUser: Bool) -> String? {
    if !isNewUser && enteredPassword.isEmpty {
        return nil
    }
    return enteredPassword
}

/// The password or access token for one server. Its page or a topic on it opens this; a new server is typed in Add server.
struct UserEditorView: View {
    @EnvironmentObject private var store: Store
    
    let selectedUser: User?
    let baseUrl: String
    let onSave: (ServerCredential) -> Bool
    let onDelete: (User) -> Bool
    let onCancel: () -> Void
    
    @State private var login: ServerLoginInput
    @State private var originalMethod: ServerLoginMethod = .password
    @State private var didLoad = false
    @State private var editor = LoginEditorState()
    @State private var gateError: String?
    /// The derived secret for a notif server (PBKDF2, off the main thread) and the server's answer take a moment.
    @State private var checking: Task<Void, Never>?
    
    init(
        selectedUser: User?,
        baseUrl: String,
        onSave: @escaping (ServerCredential) -> Bool,
        onDelete: @escaping (User) -> Bool,
        onCancel: @escaping () -> Void
    ) {
        self.selectedUser = selectedUser
        self.onSave = onSave
        self.onDelete = onDelete
        self.onCancel = onCancel
        self.baseUrl = selectedUser?.baseUrl ?? baseUrl
        _login = State(initialValue: ServerLoginInput(username: selectedUser?.username ?? ""))
    }
    
    var body: some View {
        NavigationView {
            Form {
                Section(
                    footer: isNewUser
                    ? Text(String(localized: "All topics for \(shortUrl(url: baseUrl)) use this login."))
                    : Text(String(localized: "All topics for \(shortUrl(url: baseUrl)) use this login. Leave the secret blank to keep it unchanged. Enter a new secret when changing the sign-in method."))
                ) {
                    ServerLoginFields(input: $login, submit: saveAction)
                }
                if (!login.username.isEmpty || !login.secret.isEmpty || !isNewUser),
                   let notice = UrlSecurityNotice.message(for: baseUrl, isAccessToken: login.method == .token) {
                    Text(notice).font(.footnote).foregroundColor(.secondary)
                }
                if let message = validationMessage, !isBlankNewUser {
                    Text(message).font(.footnote).foregroundColor(.secondary)
                        .accessibilityIdentifier("user-validation-error")
                }
                if let gateError {
                    InlineNotice(symbol: "exclamationmark.triangle.fill", tint: .red, text: gateError)
                        .accessibilityIdentifier("login-gate-error")
                }
                if editor.saveFailed {
                    Text(HardeningCopy.saveLoginFailed).foregroundColor(.secondary)
                        .accessibilityIdentifier("login-save-error")
                }
                if editor.deleteFailed {
                    Text(HardeningCopy.deleteLoginFailed).foregroundColor(.secondary)
                        .accessibilityIdentifier("login-delete-error")
                }
                if !isNewUser {
                    Button(HardeningCopy.deleteLogin, role: .destructive) { editor.requestDelete() }
                }
            }
            .alert(HardeningCopy.deleteTitle, isPresented: $editor.confirmingDelete) {
                Button(HardeningCopy.cancel, role: .cancel) { editor.finishDelete(confirmed: false) { true } }
                Button(HardeningCopy.deleteLogin, role: .destructive) {
                    editor.finishDelete(confirmed: true, delete: deleteAction)
                }
            } message: { Text(HardeningCopy.deleteMessage) }
            .onAppear {
                guard !didLoad else { return }
                didLoad = true
                if let selectedUser,
                   let credential = store.getBasicUser(baseUrl: selectedUser.baseUrl ?? "") {
                    originalMethod = credential.isAccessToken ? .token : .password
                    login.method = originalMethod
                    login.username = credential.isAccessToken ? "" : credential.username
                }
            }
            .onDisappear { checking?.cancel() }
            .navigationTitle(String(localized: "Sign in"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(HardeningCopy.cancel, action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: saveAction) {
                        if checking != nil {
                            ProgressView().accessibilityLabel(String(localized: "In progress"))
                        } else {
                            ConfirmLabel(title: String(localized: "Save"))
                        }
                    }
                    .confirmLook()
                    .disabled(validationMessage != nil || checking != nil)
                }
            }
        }
    }
    
    private var isNewUser: Bool {
        selectedUser == nil
    }
    
    private func saveAction() {
        // Return on the last field gets here too.
        guard validationMessage == nil, checking == nil else { return }
        let enteredSecret = passwordForUserEdit(
            enteredPassword: login.secret, storedPassword: nil, isNewUser: isNewUser
        )
        gateError = nil
        let stored = store.getBasicUser(baseUrl: baseUrl)
        if enteredSecret == nil, login.method == .password, case .basic(let storedName, _)? = stored,
           AccountCredentialGate.usernameChangeNeedsPassword(from: storedName, to: login.username, baseURL: baseUrl) {
            gateError = AccountCredentialGate.reenterPasswordMessage
            return
        }
        guard enteredSecret != nil else {
            let replacement = stored.map { current in
                current.isAccessToken ? current : .basic(username: login.username, password: current.password)
            }
            _ = editor.save { replacement.map(onSave) ?? false }
            return
        }
        checking = Task { @MainActor in
            defer { checking = nil }
            switch await login.checked(on: baseUrl) {
            case .failure(let refusal): gateError = refusal.message
            case .success(let signedIn) where !Task.isCancelled: _ = editor.save { onSave(signedIn.credential) }
            case .success: break
            }
        }
    }
    
    private func deleteAction() -> Bool {
        guard let selectedUser = selectedUser else { return false }
        return onDelete(selectedUser)
    }
    
    private var isBlankNewUser: Bool {
        isNewUser && login.username.isEmpty && login.secret.isEmpty
    }

    private var validationMessage: String? {
        guard login.canSave(isEditing: !isNewUser, originalMethod: originalMethod) else {
            if login.method == .token {
                return String(localized: "Enter a valid access token starting with tk_.")
            }
            return login.username.isEmpty ? String(localized: "Enter a username.") : String(localized: "Enter a password.")
        }
        return nil
    }
}

extension ServerLoginInput {
    struct Refusal: Error, Equatable { let message: String }
    struct SignedIn: Equatable {
        let credential: ServerCredential
        /// Topics saved in the account on the server, if it has accounts.
        let topics: [AccountTopic]
    }

    /// The credential to save for a server, or what to tell the person. A server that can't say whether the login is
    /// right (it is offline, has no accounts, or sits behind a proxy with its own password) is not a refusal.
    @MainActor func checked(on baseUrl: String, session: URLSession? = nil) async -> Result<SignedIn, Refusal> {
        let prepared: ServerCredential
        do {
            prepared = try await AccountCredentialGate.prepareOffMain(credential, baseURL: baseUrl)
        } catch {
            return .failure(Refusal(message: AccountCredentialGate.message(for: error)))
        }
        let answer = await withCheckedContinuation { continuation in
            ApiService.shared.checkLogin(baseURL: baseUrl, user: prepared, session: session) { continuation.resume(returning: $0) }
        }
        switch answer {
        case .accepted(let topics): return .success(SignedIn(credential: prepared, topics: topics))
        case .unknown: return .success(SignedIn(credential: prepared, topics: []))
        case .refused:
            return .failure(Refusal(message: method == .token
                ? String(localized: "The server didn't accept this access token.")
                : String(localized: "The username or password is wrong.")))
        }
    }
}

/// Shared copy for account editing and credential errors.
enum HardeningCopy {
    static let saveLoginFailed = String(localized: "Couldn't save this login securely. Try again.")
    static let deleteLoginFailed = String(localized: "Couldn't sign out. Try again.")
    static let deleteLogin = String(localized: "Sign out")
    static let deleteTitle = String(localized: "Sign out of this server?")
    static let deleteMessage = String(localized: "Topics on this server may need you to sign in again.")
    static let cancel = String(localized: "Cancel")
    static let close = String(localized: "Close")
    static let httpPassword = String(localized: "This server uses HTTP. Your password is sent without encryption.")
}

enum UrlSecurityNotice {
    static func message(for baseUrl: String, isAccessToken: Bool = false) -> String? {
        guard URL(string: baseUrl)?.scheme?.lowercased() == "http" else { return nil }
        return isAccessToken ? String(localized: "This server uses HTTP. Your access token is sent without encryption.") : HardeningCopy.httpPassword
    }
}

struct LoginEditorState {
    var saveFailed = false
    var deleteFailed = false
    var confirmingDelete = false
    private var deletePending = false
    mutating func save(_ action: () -> Bool) -> Bool {
        let saved = action()
        saveFailed = !saved
        return saved
    }
    mutating func requestDelete() { confirmingDelete = true; deletePending = true }
    mutating func finishDelete(confirmed: Bool, delete: () -> Bool) {
        guard deletePending else { return }
        deletePending = false
        confirmingDelete = false
        if confirmed { deleteFailed = !delete() }
    }
}

enum ServerLoginMethod: String, CaseIterable {
    case password = "Username and password"
    case token = "Access token"
}

struct ServerLoginInput {
    var method: ServerLoginMethod = .password
    var username = ""
    var secret = ""

    var credential: ServerCredential {
        method == .token ? .accessToken(secret) : .basic(username: username, password: secret)
    }

    var isValid: Bool {
        guard !secret.isEmpty else { return false }
        if method == .password { return !username.isEmpty }
        // Bearer values cannot contain whitespace or controls. The server validates the token's
        // existence, expiry and access; don't impose a fixed token length on future servers.
        return secret.hasPrefix("tk_") && secret.count > 3 && secret.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
        }
    }

    func canSave(isEditing: Bool, originalMethod: ServerLoginMethod) -> Bool {
        if isEditing && method == originalMethod && secret.isEmpty {
            return method == .token || !username.isEmpty
        }
        return isValid
    }
}

/// Shared by the add-topic login, re-authentication and Settings. Tokens stay masked and never
/// enter Password AutoFill's username/password fields.
struct ServerLoginFields: View {
    @Binding var input: ServerLoginInput
    /// The form only just asked for the login: start in its first field.
    var startsFocused = false
    /// Return on the last field.
    let submit: () -> Void
    private enum Field { case username, secret }
    @FocusState private var focused: Field?

    var body: some View {
        ForEach(ServerLoginMethod.allCases, id: \.self) { method in
            Button {
                if input.method != method {
                    input.secret = ""
                    input.method = method
                }
            } label: {
                HStack {
                    Text(LocalizedStringKey(method.rawValue)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if input.method == method {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                    }
                }
                .foregroundColor(.primary)
            }
            .accessibilityAddTraits(input.method == method ? [.isSelected] : [])
        }
        if input.method == .password {
            TextField(String(localized: "Username"), text: $input.username)
                .textContentType(.username)
                .disableAutocapitalization()
                .disableAutocorrection(true)
                .accessibilityLabel(String(localized: "Username"))
                .accessibilityIdentifier("server-username")
                .focused($focused, equals: .username)
                // A small iPhone's keyboard covers Password.
                .submitLabel(.next)
                .onSubmit { focused = .secret }
                .onAppear { if startsFocused { focused = .username } }
            SecureField(String(localized: "Password"), text: $input.secret)
                .textContentType(.password)
                .accessibilityLabel(String(localized: "Password"))
                .accessibilityIdentifier("server-password")
                .focused($focused, equals: .secret)
                .submitLabel(.go)
                .onSubmit(submit)
        } else {
            SecureField(String(localized: "Access token, tk_…"), text: $input.secret)
                .disableAutocapitalization()
                .disableAutocorrection(true)
                .accessibilityLabel(String(localized: "Access token"))
                .accessibilityIdentifier("server-access-token")
                .focused($focused, equals: .secret)
                .submitLabel(.go)
                .onSubmit(submit)
            Text(String(localized: "Paste an access token created in your server's account settings. It is stored securely in the Keychain."))
                .font(.footnote).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
