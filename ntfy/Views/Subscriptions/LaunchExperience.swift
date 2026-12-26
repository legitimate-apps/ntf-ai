// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit
import StoreKit
import UserNotifications

struct ReleaseNotes: Identifiable, Equatable {
    /// One thing that changed. From 1.40 each has a symbol and a short title; older ones are a line of text.
    struct Note: Hashable {
        var symbol = ""
        var title = ""
        let text: String
    }

    let version: String
    let notes: [Note]
    var id: String { version }
    var bullets: [String] { notes.map(\.text) }

    init(version: String, notes: [Note]) {
        self.version = version
        self.notes = notes
    }

    init(version: String, bullets: [String]) {
        self.init(version: version, notes: bullets.map { Note(text: $0) })
    }

    /// The App Store "What's New" text per release (CHANGELOG.md, drafts/whats-new-*.md). Add the new
    /// version's entry when cutting a release; a version without an entry shows no card.
    static let shipped: [ReleaseNotes] = [
        ReleaseNotes(version: "1.50.0", notes: [
            Note(symbol: "alarm", title: String(localized: "An alarm for urgent messages"),
                 text: String(localized: "Maximum priority can ring like an alarm clock for 25 seconds, while everything else stays a short ping. Choose under Settings > Notifications > Sounds.")),
            Note(symbol: "speaker.wave.2", title: String(localized: "Nine new sounds"),
                 text: String(localized: "From a soft marimba to a siren. A topic can have its own: open its settings and tap Notification sound."))
        ]),
        ReleaseNotes(version: "1.49.2", notes: [
            Note(symbol: "link", title: String(localized: "Links in short messages open"),
                 text: String(localized: "A message without a title shows its first line as the headline, and a link there couldn’t be tapped. Now it opens, in the list and on the message’s own page.")),
            Note(symbol: "hand.tap", title: String(localized: "Fixed: a freeze after a tap"),
                 text: String(localized: "After you tapped a notification whose link opens another app, notif could stop reacting until you closed and reopened it. Now it asks about the link, and everything keeps working."))
        ]),
        ReleaseNotes(version: "1.49.0", notes: [
            Note(symbol: "photo.on.rectangle.angled", title: String(localized: "Share several photos at once"),
                 text: String(localized: "Select up to 10 photos or files, tap Share and choose notif. What you write goes with the first one, and the rest arrive without a sound.")),
            Note(symbol: "bell.badge", title: String(localized: "Hear only what matters"),
                 text: String(localized: "On a busy topic, open Mute topic and pick what may ring: all messages, high and maximum priority, or only maximum. The rest still arrive, without a sound."))
        ]),
        ReleaseNotes(version: "1.48.0", notes: [
            Note(symbol: "qrcode.viewfinder", title: String(localized: "Connect an AI by scanning"),
                 text: String(localized: "In a private topic, choose Connect an AI or app and send your AI the message. Scan the code it shows, or tap its link. There’s no password or key to copy.")),
            Note(symbol: "server.rack", title: String(localized: "If you have no server yet"),
                 text: String(localized: "Add server helps you run your own. A free notif account takes you straight to your first private topic.")),
            Note(symbol: "arrowshape.turn.up.left", title: String(localized: "Write back as often as you like"),
                 text: String(localized: "When an agent’s message lets you reply, the box stays for the next one, with what you sent last above it."))
        ]),
        ReleaseNotes(version: "1.47.0", notes: [
            Note(symbol: "bell.badge", title: String(localized: "When notifications don’t arrive"),
                 text: String(localized: "Notification status, under Settings > Help and feedback, says whether they can reach you, with a button that helps if they can’t. You can send yourself a test there.")),
            Note(symbol: "photo", title: String(localized: "See it before you send it"),
                 text: String(localized: "Share a photo or file to notif and the sheet shows it first. A file you download shows its first page in the message.")),
            Note(symbol: "arrow.clockwise", title: String(localized: "Clearer when something’s off"),
                 text: String(localized: "Tap Retry in the Inbox when a server can’t be reached. An expired question loses its answer field, and low-priority messages have a mark."))
        ]),
        ReleaseNotes(version: "1.46.0", notes: [
            Note(symbol: "bell.slash", title: String(localized: "Deleted topics stay quiet"),
                 text: String(localized: "A topic you delete right after adding it no longer keeps sending notifications.")),
            Note(symbol: "link", title: String(localized: "Buttons notif can’t open"),
                 text: String(localized: "When a message has a button notif can’t open, like a file: link, the message now says so instead of leaving it out.")),
            Note(symbol: "keyboard", title: String(localized: "Smoother with a keyboard and on iPad"),
                 text: String(localized: "Return chooses Open and OK. Widening an iPad window keeps your topic open, and the Unsubscribe question stays put while messages arrive."))
        ]),
        ReleaseNotes(version: "1.45.0", notes: [
            Note(symbol: "folder", title: String(localized: "Group your topics"),
                 text: String(localized: "Show groups as sections that fold or chips that filter, or keep the plain list. Touch and hold a topic, or right-click it on a Mac, then choose Move to group.")),
            Note(symbol: "bell.slash", title: String(localized: "Topics that never notify"),
                 text: String(localized: "Turn on Keep in the app only, under Mute topic. The messages are there when you open notif.")),
            Note(symbol: "arrow.up.forward.app", title: String(localized: "Buttons that open other apps"),
                 text: String(localized: "A message can open your Home Assistant dashboard, for example. notif asks you first.")),
            Note(symbol: "number", title: String(localized: "Add a topic, land in it"),
                 text: String(localized: "The page for connecting an AI or app opens only when you tap it."))
        ]),
        ReleaseNotes(version: "1.44.0", notes: [
            Note(symbol: "laptopcomputer.and.iphone", title: String(localized: "Every topic, on all your devices"),
                 text: String(localized: "Sign in to your free notif account on another device, and every topic you follow is there, on any server, including ntfy.sh and your own. To do this, your account on ntf-ai.app now saves each topic's name and server address. Your logins for those servers stay on each device.")),
            Note(symbol: "list.number", title: String(localized: "Messages in your server's order"),
                 text: String(localized: "Messages sent in the same second now show in the order your server lists them. A quick burst from a script or an agent used to come out shuffled."))
        ]),
        ReleaseNotes(version: "1.43.0", notes: [
            Note(symbol: "macwindow", title: String(localized: "One column on the Mac again"),
                 text: String(localized: "Messages, topics and settings open in the same column, as they did before 1.41.")),
            Note(symbol: "hare", title: String(localized: "Quicker when you come back"),
                 text: String(localized: "notif no longer redraws every message each time it checks for new ones. You’ll notice it most on a Mac with many topics."))
        ]),
        ReleaseNotes(version: "1.42.0", notes: [
            Note(symbol: "arrow.uturn.backward", title: String(localized: "Undo a delete"),
                 text: String(localized: "Deleted the wrong message? Tap Undo within six seconds and it’s back, with its files.")),
            Note(symbol: "checkmark.message", title: String(localized: "Agents know it arrived"),
                 text: String(localized: "An agent can check that its question reached this device. You can turn that off in Settings."))
        ]),
        ReleaseNotes(version: "1.41.0", notes: [
            Note(symbol: "bubble.left.and.bubble.right", title: String(localized: "Answer right under the question"),
                 text: String(localized: "Choices, dates, numbers and forms sit under the question, with one Send.")),
            Note(symbol: "sidebar.left", title: String(localized: "Two panes on iPad"),
                 text: String(localized: "Your messages stay on the left while you read one on the right.")),
            Note(symbol: "server.rack", title: String(localized: "A page for your servers"),
                 text: String(localized: "Add a server by its address in Settings. Each one shows its sign-in and its topics.")),
            Note(symbol: "slider.horizontal.3", title: String(localized: "Topic settings"),
                 text: String(localized: "Name, icon, sound, mute and encryption are on one page, in the topic's menu."))
        ]),
        ReleaseNotes(version: "1.40.0", notes: [
            Note(symbol: "person.crop.circle", title: String(localized: "Free accounts"),
                 text: String(localized: "Create a free notif account, no email needed. Sign in on your other devices and your topics are there too.")),
            Note(symbol: "lock", title: String(localized: "Private topics"),
                 text: String(localized: "Private topics are only for you and the agents you give a key. Messages notif sends there are encrypted, and you can revoke a key any time.")),
            Note(symbol: "envelope.open", title: String(localized: "Invitations"),
                 text: String(localized: "An agent can invite you to a new topic. Join or dismiss it from the notification or the Inbox."))
        ]),
        ReleaseNotes(version: "1.39.0", bullets: [
            String(localized: "An agent's question now shows on the Lock Screen, and a pinch on Apple Watch can no longer approve one by accident."),
            String(localized: "If an agent doesn't confirm your answer within a minute, the question tells you. The ✅ clears once it does. Thanks to MoonCaves."),
            String(localized: "Messages you read show as read on your other devices, and Compact layout works again.")
        ]),
        ReleaseNotes(version: "1.38.0", bullets: [
            String(localized: "NTF-AI is now called notif. Your topics, messages and settings stay as they are."),
            String(localized: "After Mark all read or Clear all, tapping the Undo bar no longer opens the message behind it.")
        ]),
        ReleaseNotes(version: "1.37.0", bullets: [
            String(localized: "On macOS 27, new installs show as NTF-AI in Finder and Spotlight. If yours still says “ntfy”, move it to the Trash and install it again; your topics and messages stay."),
            String(localized: "Setup tips for your own server now name the built-in server ntf-ai.app.")
        ]),
        ReleaseNotes(version: "1.36.0", bullets: [
            String(localized: "Give a topic its own icon: choose Topic icon in its menu and pick a photo, a file, an emoji or an image from a web address."),
            String(localized: "Markdown files attached to a message open formatted. Switch to Raw to see the text as it was sent."),
            String(localized: "Code blocks show in color, and diffs mark added and removed lines.")
        ]),
        ReleaseNotes(version: "1.35.0", bullets: [
            String(localized: "Tap the envelope at the top of the Inbox to mark everything read. Undo brings it back."),
            String(localized: "VoiceOver no longer reads “Not needed” twice on a question.")
        ]),
        ReleaseNotes(version: "1.34.0", bullets: [
            String(localized: "Messages written in Markdown show headings, lists, tables, quotes and code blocks. Pictures in them load only when you tap them."),
            String(localized: "Each topic in Topics shows how many unread messages it has."),
            String(localized: "Turn on Compact layout in a topic's menu to see more messages at once, with a small thumbnail for pictures."),
            String(localized: "The message list no longer jumps while you scroll.")
        ]),
        ReleaseNotes(version: "1.33.0", bullets: [
            String(localized: "Mark all read marks every unread message as read in one go. Find it in the Activity menu, or press Shift-Command-U on a Mac."),
            String(localized: "The app icon and the Inbox tab now show the same unread count. Waiting on you keeps its own count of open questions."),
            String(localized: "An agent's question with a time limit closes on time on all your devices. Clearing a question clears it everywhere and tells the agent."),
            String(localized: "On a Mac, NTF-AI catches up on new messages when you come back to it, and Clear all no longer freezes the app.")
        ]),
        ReleaseNotes(version: "1.32.0", bullets: [
            String(localized: "Pictures from your agents show right in the notification and in the list."),
            String(localized: "Photos you send go as JPEG, which agents can read. Your location isn't sent."),
            String(localized: "Clear all in Waiting on you asks before it clears.")
        ]),
        ReleaseNotes(version: "1.31.0", bullets: [
            String(localized: "The app's own server is now called ntf-ai.app. ntfy-me.com is the same server, so your existing topics keep working."),
            String(localized: "If your own ntfy server isn't sending wake-ups, Notification status shows the server setting that fixes it. If you can't change the server, you can let ntf-ai.app watch its public topics instead. It stays off unless you turn it on for that server.")
        ]),
        ReleaseNotes(version: "1.30.0", bullets: [
            String(localized: "Public ntfy.sh topics can get instant banners even with ntfy.sh credentials saved. For topics that require a login, open the app or refresh to see new messages."),
            String(localized: "Public topics added as http://ntfy.sh or www.ntfy.sh can get instant banners too."),
            String(localized: "Notification status shows the banner problems it can find for each topic, including a self-hosted server that may not be forwarding wake-ups."),
            String(localized: "Background wake-ups can renew instant banners. If banners stop, open NTF-AI to refresh push setup.")
        ]),
        ReleaseNotes(version: "1.29.0", bullets: [
            String(localized: "Topics on ntfy.sh now get instant banners: ntfy-me.com watches them and wakes your device when a message arrives."),
            String(localized: "Your own ntfy server gets instant banners with its usual setting, upstream-base-url: https://ntfy.sh, so the official ntfy app keeps working too."),
            String(localized: "You can turn this off anytime in Settings.")
        ]),
        ReleaseNotes(version: "1.28.0", bullets: [
            String(localized: "Clear all empties Waiting on you at once: touch and hold its header. Undo brings it back."),
            String(localized: "Only questions from agents wait on you. Messages with plain buttons, like a smart-home alert, stay in Activity."),
            String(localized: "Waiting on you lists the newest question first."),
            String(localized: "Plain buttons can be tapped again, and an answered question shows the answer you chose."),
            String(localized: "Share a topic, a message or a file, or copy a topic's curl or ntf command."),
            String(localized: "Send feedback from Settings, or shake your device to open the form."),
            String(localized: "New setting: Use buttons without unlocking lets you answer from the lock screen.")
        ]),
        ReleaseNotes(version: "1.27.0", bullets: [
            String(localized: "Agents can ask for a choice, a number, a date, some text or a short form, and you answer right in the app."),
            String(localized: "See which agent is asking, with its name and picture in the app and in notifications."),
            String(localized: "Questions with a deadline show the time left, and an agent can withdraw a question it no longer needs."),
            String(localized: "Agent reminders: an unanswered question can alert you again, or remind you silently."),
            String(localized: "Answer buttons are easier to read in light and dark mode.")
        ]),
        ReleaseNotes(version: "1.26.0", bullets: [
            String(localized: "Inbox lists the questions agents ask you under Waiting on you, and everything else under Activity."),
            String(localized: "Answer an agent from the notification with a button or a typed reply. A blue tick shows the agent got it."),
            String(localized: "Connect an agent shows how to link an agent or a script to a topic."),
            String(localized: "Denser message lists: long messages fold to six lines, and row actions are in the long-press menu."),
            String(localized: "A new emerald look and app icon.")
        ]),
        ReleaseNotes(version: "1.25.0", bullets: [
            String(localized: "NTF-AI. Same app, same topics, same settings.")
        ]),
        ReleaseNotes(version: "1.24.0", bullets: [
            String(localized: "The next poll fetches messages missed by dropped pushes, while they remain in the server cache."),
            String(localized: "Use Read messages in Shortcuts to read stored messages from a topic."),
            String(localized: "Choose Topics saved in account when adding a subscription on a server you are signed in to."),
            String(localized: "Notification status now shows iOS settings that hide or delay alerts."),
            String(localized: "See when you subscribed in Topic details. Older subscriptions show Unknown."),
            String(localized: "Long message links work in full, words wrap normally, and Markdown code follows text size changes.")
        ]),
        ReleaseNotes(version: "1.23.0", bullets: [
            String(localized: "Schedule Quiet hours, with exceptions for priority 5 and chosen topics."),
            String(localized: "Run HTTP notification buttons without opening the app. Unlocking is still required."),
            String(localized: "Send messages from Shortcuts and Siri."),
            String(localized: "Use Alert if quiet to be notified when a topic receives no messages."),
            String(localized: "Read code blocks in monospace and choose to open web links in app."),
            String(localized: "Fix silent fallback notifications when a message cannot be fetched.")
        ]),
        ReleaseNotes(version: "1.22.0", bullets: [
            String(localized: "Choose a notification sound for each topic, or import one from Files."),
            String(localized: "Removed topics stop sending notifications, even if the first unsubscribe attempt fails."),
            String(localized: "View and share diagnostic reports from Settings > About. Reports stay on your phone.")
        ]),
        ReleaseNotes(version: "1.21.0", bullets: [
            String(localized: "Send messages with an optional title, priority, tags and an attachment from a topic screen."),
            String(localized: "Share links, text, photos and files to your subscribed topics from other apps."),
            String(localized: "Messages that already alerted you no longer alert again when received a second time."),
            String(localized: "See when a server refuses sign-in, with a button in the topic screen to check the server user.")
        ]),
        ReleaseNotes(version: "1.20.0", bullets: [
            String(localized: "Message images no longer disappear from the app after appearing in a notification."),
            String(localized: "The app and its notifications now support Spanish, Italian, Polish, Dutch and French, following your phone's language.")
        ]),
        ReleaseNotes(version: "1.19.0", bullets: [
            String(localized: "The app and its notifications now follow your phone's language when it is German."),
            String(localized: "Sign in to a server with an access token instead of a username and password."),
            String(localized: "Mute a topic for a while or until you turn it back on. Messages stay in history and arrive quietly in Notification Center."),
            String(localized: "Show a topic's QR code to share its address, or scan a code from Add subscription to subscribe."),
            String(localized: "Base64-encoded text messages now show their decoded text. Binary messages show a short explanation."),
            String(localized: "VoiceOver gives controls, priorities and attachments clearer names.")
        ]),
        ReleaseNotes(version: "1.18.0", bullets: [
            String(localized: "Open ntfy-me.com topic links in the app. A topic you already follow opens its messages; a new topic has its server and name filled in, ready for you to tap Subscribe."),
            String(localized: "Marking a topic read can update your other devices with fewer requests on ntfy-me.com and self-hosted servers that support it."),
            String(localized: "A server limit on sending no longer pauses message refreshes."),
            String(localized: "For self-hosted HTTPS topics, Settings → Notification status can check whether ntfy-me.com receives forwarded wake-ups. It asks before sending one visible test message. This checks forwarding, not delivery to your phone.")
        ]),
        ReleaseNotes(version: "1.17.0", bullets: [
            String(localized: "If notifications are turned off for the app, or a topic can't refresh, the app now says why and how to fix it. Settings → Notification status checks that this phone is set up for push and can repair it."),
            String(localized: "Priority 4 and 5 messages can now break through Focus and the Notification Summary when Time Sensitive notifications are allowed in iOS and Focus settings."),
            String(localized: "Swipe a message to mark it read or unread. Long-press a topic to pin it, mark it read or unsubscribe."),
            String(localized: "Settings → Notification history sets how long notifications are kept on this phone. Until you choose a limit, everything is kept. Long topics open on their newest messages, and you can search a topic's whole history."),
            String(localized: "Notification buttons can copy text, such as a code, to the clipboard."),
            String(localized: "A new topic has a \"Send a test notification\" button, so you can see a notification arrive without a computer.")
        ]),
        ReleaseNotes(version: "1.16.0", bullets: [
            String(localized: "On a Mac, notification buttons such as Approve now work right from the banner."),
            String(localized: "Tapping an action button twice sends it once, and a busy server is retried instead of showing a false failure."),
            String(localized: "Clearer server hints: topics on ntfy.sh explain that they get no instant banners in this app, adding a topic reminds you where your scripts must send, and the self-hosting and migration guides are one tap away."),
            String(localized: "Reading or dismissing notifications on a self-hosted topic now helps clear them on your other devices."),
            String(localized: "Settings → About → Licenses lists the open-source software the app is built on.")
        ])
    ]
}

enum LaunchExperiencePolicy {
    /// Treat omitted trailing components as zero (1.17 and 1.17.0 are the same).
    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    struct Update: Equatable {
        let entries: [ReleaseNotes]
        let recordNow: Bool
    }

    static func update(current: String, lastSeen: String?, hasSubscriptions: Bool,
                       entries: [ReleaseNotes] = ReleaseNotes.shipped) -> Update {
        if let lastSeen, !isNewer(current, than: lastSeen) {
            return Update(entries: [], recordNow: false)
        }
        let eligible = entries.filter { entry in
            guard !isNewer(entry.version, than: current) else { return false }
            if let lastSeen { return isNewer(entry.version, than: lastSeen) }
            // Updating from a release before this card existed: the user never saw any of these notes.
            return hasSubscriptions
        }.sorted { isNewer($0.version, than: $1.version) }
        let selected = Array(eligible.prefix(2))
        return Update(entries: selected, recordNow: selected.isEmpty)
    }

    static let minimumInstallAge: TimeInterval = 3 * 24 * 60 * 60
}

/// One process session owns notice suppression, even after returning from a topic or switching tabs.
final class LaunchExperience: ObservableObject {
    static let shared = LaunchExperience()
    static let seenKey = "whatsNewLastSeenVersion"
    static let reviewKey = "reviewLastPromptedVersion"
    static let firstLaunchKey = "reviewFirstLaunchDate"
    let current: String
    @Published var showingWhatsNew = false
    private(set) var entries: [ReleaseNotes] = []
    private var prepared = false
    /// Seam for per-topic delivery health (feat/delivery-health): false while any topic is failing.
    static var topicsHealthy: () -> Bool = {
        let keys = (Store.shared.getSubscriptions() ?? []).map { $0.objectID.uriRepresentation().absoluteString }
        return FcmSubscriptionReconciler.shared.isPushSetupComplete && DeliveryHealthMonitor.shared.healthy(keys: keys)
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard,
         current: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0") {
        self.defaults = defaults
        self.current = current
        #if DEBUG
        // Simulator evidence can seed an update and elapsed install age without changing Info.plist.
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "-ntfyDebugLastSeenVersion"), i + 1 < arguments.count {
            defaults.set(arguments[i + 1], forKey: Self.seenKey)
        }
        if let i = arguments.firstIndex(of: "-ntfyDebugFirstLaunchDays"), i + 1 < arguments.count,
           let days = Double(arguments[i + 1]) {
            defaults.set(Date().addingTimeInterval(-days * 86400), forKey: Self.firstLaunchKey)
        }
        #endif
    }

    func prepare(hasSubscriptions: Bool, now: Date = Date()) {
        guard !prepared else { return }
        prepared = true
        if defaults.object(forKey: Self.firstLaunchKey) == nil {
            // Existing users should not have to wait another three days for this new feature.
            defaults.set(hasSubscriptions ? now.addingTimeInterval(-LaunchExperiencePolicy.minimumInstallAge) : now,
                         forKey: Self.firstLaunchKey)
        }
        let update = LaunchExperiencePolicy.update(current: current,
            lastSeen: defaults.string(forKey: Self.seenKey), hasSubscriptions: hasSubscriptions)
        entries = update.entries
        if update.recordNow { defaults.set(current, forKey: Self.seenKey) }
    }

    /// True when the card is shown, so the caller leaves this foreground to it alone.
    @discardableResult
    func presentWhatsNew() -> Bool {
        guard !entries.isEmpty else { return false }
        showingWhatsNew = true
        return true
    }

    func dismissWhatsNew() {
        defaults.set(current, forKey: Self.seenKey)
        entries = []
    }
}

struct WhatsNewView: View {
    let entries: [ReleaseNotes]
    let onContinue: () -> Void

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 22) {
                            ForEach(entry.notes, id: \.self) { NoteRow(note: $0) }
                            Text(String(localized: "Version \(entry.version)"))
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(24)
            }
            // Pinned below the notes, so Continue never scrolls out of reach.
            .modifier(BottomBar {
                Button(action: onContinue) {
                    Text(String(localized: "Continue")).frame(maxWidth: .infinity)
                }
                .brandProminentButton()
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            })
            .navigationTitle(String(localized: "What's new"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

private struct NoteRow: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @ScaledMetric(relativeTo: .title2) private var column: CGFloat = 36
    let note: ReleaseNotes.Note

    var body: some View {
        if note.title.isEmpty {
            Text(note.text).fixedSize(horizontal: false, vertical: true)
        } else if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: 8) { symbol; words }
        } else {
            HStack(alignment: .top, spacing: 16) { symbol.frame(width: column); words }
        }
    }

    private var symbol: some View {
        Image(systemName: note.symbol).font(.title).foregroundColor(.accentColor).accessibilityHidden(true)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(note.title).font(.headline)
            Text(note.text).foregroundColor(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// A control pinned to the bottom edge: iOS 26's safe-area bar, which joins the scroll-edge effect,
/// or a safe-area inset on the bar material before it.
struct BottomBar<Bar: View>: ViewModifier {
    let bar: Bar

    init(@ViewBuilder _ bar: () -> Bar) { self.bar = bar() }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.safeAreaBar(edge: .bottom) { bar }
        } else {
            content.safeAreaInset(edge: .bottom) { bar.padding(.top, 8).background(.bar) }
        }
    }
}
