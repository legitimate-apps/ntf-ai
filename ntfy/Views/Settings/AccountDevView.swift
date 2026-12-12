// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
#if DEBUG
import SwiftUI

/// Developer-only harness for the accounts core (sign up/in/out, private topics, vault state)
/// until the designed account screens land. Not compiled into release builds.
struct AccountDevView: View {
    @State private var baseURL = "https://ntfy.sh"
    @State private var username = ""
    @State private var password = ""
    @State private var recoveryCode = ""
    @State private var output = ""
    @ObservedObject private var center = AccountCenter.shared

    private var session: AccountSession { center.session(for: baseURL) }

    var body: some View {
        Form {
            Section(header: Text(verbatim: "Server")) {
                TextField(text: $baseURL) { Text(verbatim: "Base URL") }
                    .autocapitalization(.none).disableAutocorrection(true)
                TextField(text: $username) { Text(verbatim: "Username") }
                    .autocapitalization(.none).disableAutocorrection(true)
                SecureField(text: $password) { Text(verbatim: "Password") }
                TextField(text: $recoveryCode) { Text(verbatim: "Recovery code") }
                    .autocapitalization(.allCharacters).disableAutocorrection(true)
            }
            Section(header: Text(verbatim: "Actions")) {
                action("Sign up") { try await session.signUp(username: username, password: password).map { "Recovery code: \($0)" } ?? "Signed up" }
                action("Sign in") { try await session.signIn(username: username, password: password).map { "Recovery code: \($0)" } ?? "Signed in" }
                action("Recover") { try await session.recover(username: username, recoveryCode: recoveryCode, newPassword: password); return "Recovered" }
                action("Sync") { await session.sync(); return "Synced" }
                action("New private topic") { try await session.createPrivateTopic(displayName: "Private").topic }
                action("Sign out") { await session.signOut(); return "Signed out" }
            }
            Section(header: Text(verbatim: "State")) {
                Text(verbatim: "user: \(session.username ?? "-")")
                Text(verbatim: "vault: \(String(describing: session.vaultState))")
                Text(verbatim: "private topics: \(String(describing: session.privateTopicAvailability))")
                Text(verbatim: output).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle(Text(verbatim: "Account (developer)"))
    }

    private func action(_ title: String, _ run: @escaping () async throws -> String) -> some View {
        Button(title) {
            Task { @MainActor in
                do { output = try await run() } catch { output = "Error: \(error)" }
            }
        }
    }
}
#endif
