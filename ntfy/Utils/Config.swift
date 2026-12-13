// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

enum Config {
    static var appBaseUrl: String {
        string(for: "AppBaseURL")
    }
    
    // MARK: - Build identity
    //
    // Set in Configuration/*.xcconfig and carried in both the app's and the extension's Info.plist,
    // so the source names no signing identity. Keychain items and the shared container are keyed by
    // these, so a shipped build must keep the values it shipped with.

    /// The app's bundle id; the prefix of every Keychain service name.
    static var bundleIdBase: String {
        string(for: "AppBundleIdBase")
    }

    /// App Group shared by the app and the notification extension.
    static var appGroupId: String {
        string(for: "AppGroupId")
    }

    /// Keychain access group shared by the app and the extension, without the team prefix.
    static var keychainGroup: String {
        string(for: "AppKeychainGroup")
    }

    /// The `upstream-base-url` line a self-hosted server needs so its messages reach this app instantly.
    static var upstreamConfigLine: String {
        "upstream-base-url: \(HostedServer.publicURL(normalizeBaseUrl(appBaseUrl)))"
    }

    /// The "Instant banners for ntfy.sh and other servers" setting (`NtfyShBridge`), on by default.
    /// Read here because Config also compiles into the extensions, which don't carry the bridge.
    static let ntfyShBridgeKey = "ntfyShBridgeEnabled"
    static var ntfyShBridgeEnabled: Bool {
        (UserDefaults(suiteName: appGroupId) ?? .standard).object(forKey: ntfyShBridgeKey) as? Bool ?? true
    }

    /// ntfy.sh pushes to the official app's Firebase project, not this app's, so banners for its
    /// topics come through the bridge (`NtfyShBridge`): on by default, and the copy says what it shares.
    static func ntfyShDeliveryHint(baseUrl: String, bridgeOn: Bool = ntfyShBridgeEnabled) -> String? {
        guard let host = URL(string: normalizeBaseUrl(baseUrl))?.host?.lowercased(), host == "ntfy.sh" || host == "www.ntfy.sh" else { return nil }
        if bridgeOn {
            return String(localized: "For instant banners, \(shortUrl(url: normalizeBaseUrl(appBaseUrl))) watches your ntfy.sh topics. It keeps no message text.")
        }
        return String(localized: "Instant banners for ntfy.sh and other servers is off in Settings, so messages on ntfy.sh appear only when you open the app or refresh. See \(migrateUrl).")
    }

    static var build: String {
        string(for: "CFBundleVersion")
    }
    
    static var version: String {
        string(for: "CFBundleShortVersionString")
    }
    
    static var osVersion: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return String(os.majorVersion) + "." + String(os.minorVersion) + "." + String(os.patchVersion)
    }
    
    // MARK: - Outward links
    //
    // Single source of truth for every link the app opens. These used to be
    // string literals inline in AboutView, which is how a shipped build ended
    // up sending "Rate the app" to UPSTREAM's App Store listing and "Report a
    // bug" to upstream's issue tracker. Keeping them here means a fork-wide
    // rename touches one file, and a wrong id is visible next to the right one.

    /// This app's App Store id, from `APP_STORE_ID`; nil in a build that sets none.
    ///
    /// Upstream ntfy is `1625396347`. That is a DIFFERENT app on a different
    /// team — never point our review or listing links at it.
    static var appStoreId: String? {
        let id = (Bundle.main.infoDictionary?["AppStoreId"] as? String)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return id.isEmpty ? nil : id
    }

    /// Deep link to the App Store review composer; nil without an App Store id.
    ///
    /// `?action=write-review` opens the review sheet directly. Without it the
    /// user lands on the listing and has to find "Write a Review" themselves,
    /// which is most of the reason a "Rate the app" button gets abandoned.
    static var reviewUrl: String? {
        appStoreId.map { "https://apps.apple.com/app/id\($0)?action=write-review" }
    }

    /// This app's App Store listing; nil without an App Store id.
    static var appStoreListingUrl: String? {
        appStoreId.map { "https://apps.apple.com/app/id\($0)" }
    }

    /// Moving a topic from the official app or keeping it on ntfy.sh.
    static let migrateUrl = "https://ntf-ai.app/docs/migrate"

    static let selfHostingUrl = "https://ntf-ai.app/docs/self-hosting"

    /// Where OUR users report OUR bugs. Reports about this fork must not land
    /// on upstream's tracker; they are a different project with a different
    /// maintainer who did not ship this code.
    ///
    /// Shipped builds before 1.16 link the support page on GitHub Pages, which
    /// now forwards here.
    static let supportUrl = "https://ntf-ai.app/docs/support"
    static let privacyUrl = "https://ntf-ai.app/docs/privacy"

    /// The quick start for this app's default server. It is the primary help link: its examples
    /// publish to ntf-ai.app, where new topics live. ntfy.sh's own pages publish to ntfy.sh, so a
    /// newcomer who followed them sent their first message to a server the app was not listening to.
    static let helpUrl = "https://ntf-ai.app/"


    static private func string(for key: String) -> String {
        Bundle.main.infoDictionary?[key] as! String
    }
}
