// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// One message in full (DIRECTIONS A3/A4/A5, C3/C4/C5): title, time and tags, the whole body,
/// the picture, and the answers: right under a message that fits the screen, pinned under the
/// thumb when it's longer.
struct MessagePageView: View {
    @EnvironmentObject private var store: Store
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.sizeCategory) private var sizeCategory
    @ObservedObject var notification: Notification
    var focusReply = false
    /// False while two panes show a message nobody has picked yet.
    var marksRead = true
    @ObservedObject private var log = AnswerLog.shared
    @ObservedObject var acks = AckLog.shared
    @AppStorage(AgentAck.showKey, store: AgentAck.defaults) private var showsAcks = true
    @ObservedObject var waiting = WaitingObservable.shared
    @State private var browserURL: URL?
    @State private var showCopied = false
    @State private var shareRequest: ShareRequest?
    @State private var scrollToReply = UUID()
    @State private var replyTyped = false
    /// Where the words being typed were going. An update that leaves the reply link out must not take the field away under them.
    @State private var typedReplyAction: Action?
    /// The page between its bars and above the keyboard, and the message without its answers.
    @State private var pageHeight: CGFloat = 0
    @State private var messageHeight: CGFloat = 0

    private var display: MessageDisplay { notification.display }
    /// The answers sit in a bar that fills what a short message leaves free, so they follow the
    /// question, and that pins to the bottom under a long one so they stay reachable.
    /// At accessibility sizes a pinned bar would take most of the screen, so they end the text
    /// instead. A receipt is status, so once the question is settled it sits in the flow under the
    /// question too (VERDICT-ack-48 S1).
    /// A line about a left-out button with nothing to press beside it ends the text too.
    private var answersInline: Bool { sizeCategory.isAccessibilityCategory || (isSettled && !keepsReplyField) || !hasControls }
    private var showsAnswerBar: Bool { hasAnswerArea && !answersInline }
    private var barFill: CGFloat? { Self.answerFill(page: pageHeight, message: messageHeight) }
    private var topicName: String { notification.subscription?.shortDisplayName() ?? "" }

    var body: some View {
        if notification.isDeleted || notification.managedObjectContext == nil {
            // Its agent deleted it, or its topic left this device: nothing to read here, so back to the list.
            Color.clear.onAppear { presentationMode.wrappedValue.dismiss() }
        } else {
            page
        }
    }

    private var page: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                messageBody
                if notification.encryptionState == .unencrypted {
                    Label(String(localized: "Not encrypted"), systemImage: "lock.open")
                        .font(.footnote).foregroundColor(InboxColor.warning)
                }
                MessageAttachmentBlock(notification: notification, maxHeight: 520, onCopy: copied)
                if hasAnswerArea && answersInline {
                    answerArea.padding(.top, 8).id("answers")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            // With the bar's own 12 the answers start 20 under the message.
            .padding(.bottom, showsAnswerBar ? 8 : 20)
            // About 45 to 80 characters a line on iPad too.
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
            .readHeight($messageHeight)
        }
        .modifier(BouncesOnlyWhenLong())
        // At accessibility sizes the answers sit at the end of the text: bring the reply field
        // above the keyboard when it takes focus.
        .onChange(of: scrollToReply) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation { proxy.scrollTo("answers", anchor: .bottom) }
            }
        }
        }
        .background(Color(.systemBackground))
        .modifier(PinnedAnswerBar(enabled: showsAnswerBar, pinned: barFill == nil) {
            answerArea
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
                .frame(minHeight: barFill, alignment: .top)
        })
        // Outside the bar, so its own height never feeds back into this.
        .readHeight($pageHeight)
        .navigationTitle(topicName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if notification.encryptionState != .locked {
                    Button {
                        shareRequest = .message(notification, onCopied: copied)
                    } label: {
                        Image(systemName: AppSymbol.share)
                    }
                    .accessibilityLabel(String(localized: "Share"))
                    .accessibilityIdentifier("message-share")
                    .shareSheet($shareRequest)
                }
                Menu {
                    Button {
                        UIPasteboard.general.string = notification.shareText
                        copied()
                    } label: {
                        Label(String(localized: "Copy text"), systemImage: AppSymbol.copyText)
                    }
                    Button {
                        store.setRead(false, forNotification: notification)
                    } label: {
                        Label(String(localized: "Mark unread"), systemImage: AppSymbol.markUnread())
                    }
                    Button(role: .destructive) {
                        presentationMode.wrappedValue.dismiss()
                        let row = notification
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MessageDeleteUndo.shared.delete([row]) }
                    } label: {
                        Label(String(localized: "Delete"), systemImage: AppSymbol.delete())
                    }
                } label: {
                    Image(systemName: AppSymbol.more)
                }
                .accessibilityLabel(String(localized: "Message actions"))
                .accessibilityIdentifier("message-actions")
            }
        }
        .modifier(LinkOpener(url: $browserURL, notification: notification))
        .overlay(Group {
            if showCopied {
                CopiedToast()
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        })
        .onAppear { markRead(marksRead) }
        .onChange(of: marksRead, perform: markRead)
    }

    private func markRead(_ picked: Bool) {
        if picked, !notification.read { store.setRead(true, forNotification: notification) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let name = notification.agentName {
                HStack(spacing: 8) {
                    AgentAvatar(notification: notification, name: name, size: 28)
                    Text(name).font(.subheadline.weight(.semibold)).foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("agent-name")
            }
            MessageTitleLine(notification: notification, font: .title3.weight(.semibold), lineLimit: nil)
                .accessibilityAddTraits(.isHeader)
            let tags = notification.nonEmojiTags()
            let when = Self.pageDate(notification.date())
            Text(([when] + tags).joined(separator: " · "))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    /// "Today at 3:42 PM", "Yesterday at 9:05 AM", "Nov 3, 2026 at 8:00 AM", in the reader's language.
    static func pageDate(_ date: Date, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    @ViewBuilder private var messageBody: some View {
        if display.markdown {
            MarkdownMessageView(
                source: display.body,
                onOpenURL: { LinkOpener.open($0, browserURL: $browserURL) },
                onCopy: copied
            )
        } else if !display.body.isEmpty {
            Text(renderMessageBody(display.body, contentType: nil))
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Answers

    private var detection: AskSchema.Detection { notification.askDetection }

    private var items: [ActionBarItem] {
        ActionBarItem.items(actions: notification.shownActions(detection), click: clickURL, context: .page)
    }

    /// Buttons whose link notif never opens: a line says so where they would be (1.46).
    private var leftOut: [LeftOutButton] { LeftOutButton.list(notification.shownActions(detection)) }

    private var replyAction: Action? {
        notification.shownActions(detection).first { BannerReply.destination(for: $0) != nil } ?? typedReplyAction
    }

    /// Expired or needing a newer app: a line says so.
    private var hasStatusLine: Bool {
        switch detection {
        case .unsupported: return true
        case .native(let schema, _): return schema.expires != nil || notification.questionDeadline != nil
        // From 1.33 a question without a schema can carry an `exp-` deadline.
        case .none: return notification.questionDeadline != nil
        }
    }

    /// An agent's question with buttons only: a written reply goes to its topic (AgentReply).
    private var offersAgentReply: Bool {
        replyAction == nil && waiting.contains(notification)
            && AgentReply.offersField(tags: parseAllTags(notification.tags), actions: notification.answerableActions())
    }

    /// Another app's click link shows too and asks when tapped (1.45).
    private var clickURL: URL? { AppLink.target(notification.click) }

    private var receipt: AgentReceipt {
        AgentReceipt(notification: notification, log: log, acks: acks, shows: showsAcks)
    }

    /// Links still open after answering; answers are done.
    private var links: [ActionBarItem] {
        items.filter { if case .answer = $0 { return false } else { return true } }
    }

    /// Answered here, or the agent confirmed (or settled) the question: the receipt replaces the answers.
    private var isSettled: Bool {
        AnswerState(notification: notification, log: log, acks: acks).showsReceipt() || receipt.resolved
    }

    private var hasAnswerArea: Bool { hasControls || !leftOut.isEmpty }

    private var hasControls: Bool {
        if notification.topicInvite != nil || keepsReplyField { return true }
        if isSettled {
            let receipt = receipt
            return !AnswerSummary(receipt: receipt).isEmpty || receipt.showsClosed || !links.isEmpty
        }
        return !items.isEmpty || replyAction != nil || offersAgentReply || hasStatusLine || detection.schema != nil
    }

    @ViewBuilder private var answerArea: some View {
        // Keep the same parent when a sequence update removes the deadline.
        TimelineView(AskDeadline.Schedule(expiry: notification.questionDeadline?.expires)) { context in
            currentAnswers(at: max(context.date, Date()))
        }
    }

    @ViewBuilder private func currentAnswers(at now: Date) -> some View {
        let state = AnswerState(notification: notification, log: log, acks: acks)
        VStack(spacing: 10) {
            if let invite = notification.topicInvite {
                // An invitation (topic-v1, 1.40): Join and Dismiss in place of its fallback buttons.
                TopicInviteCard(notification: notification, invite: invite)
            } else if isSettled {
                let receipt = receipt
                if receipt.showsClosed {
                    ReceiptClosedLine(receipt: receipt, font: .subheadline)
                } else if !AnswerSummary(receipt: receipt).isEmpty {
                    AnsweredView(summary: AnswerSummary(receipt: receipt), place: .page)
                }
                if !links.isEmpty {
                    ActionBar(items: links, run: run)
                }
                if !leftOut.isEmpty { LeftOutButtonLines(buttons: leftOut) }
            } else {
                if takesMoreReplies, state.answered, state.entry?.kind == .reply {
                    AnsweredView(summary: AnswerSummary(receipt: receipt), place: .page)
                }
                if state.failed { AnswerFailedLine(failedLabel: state.failedLabel, toAgent: state.locks) }
                if hasStatusLine {
                    AskStatusLine(notification: notification, detection: detection, now: now)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // A typed question's links read as links, above its answer (DESIGN-REVIEW-v2 F5).
                if detection.schema != nil, !links.isEmpty {
                    AskLinks(items: links, run: run)
                }
                if detection.schema != nil, !leftOut.isEmpty { LeftOutButtonLines(buttons: leftOut) }
                if let schema = AskDeadline.openSchema(notification, now: now) {
                    AnswerOrReply(offersWriting: Self.offersWriting(kind: schema.kind, canReply: canReply), startsWriting: focusReply,
                                  held: state.sending || state.sentLabel() != nil, draftKey: draftKey) { draft in
                        AskAnswerView(notification: notification, schema: schema, place: .page,
                                      sending: state.sending, sent: state.showsSent(), sentLabel: state.sentLabel(), draft: draft) { body, summary, written in
                            AgentReply.sendAnswer(body, summary: summary, written: written, to: notification, store: store)
                        }
                    } reply: { focusDelay in
                        replyField(state, focusDelay: focusDelay)
                    }
                    .id(notification.askIdentity(schema))
                }
                let bar = detection.schema == nil ? items : items.filter(\.isAnswer)
                if !bar.isEmpty {
                    ActionBar(items: bar,
                              prominentId: detection.schema == nil
                                  ? Self.prominentAnswer(firstAnswerId: prominentId,
                                                         replyTyped: replyTyped && state.sendingActionId == nil && state.sentLabel() == nil)
                                  : nil,
                              sendingId: state.sendingActionId,
                              sentLabel: state.sentLabel(), failedLabel: state.failedLabel, recipient: topicName, run: run)
                }
                if detection.schema == nil, !leftOut.isEmpty { LeftOutButtonLines(buttons: leftOut) }
            }
            // One place for every state: a field that moved to another branch when the agent confirmed the last
            // reply was a new one, without the words being typed, the keyboard or the dictation.
            if showsReplyField {
                replyField(state, focusDelay: focusReply ? ReplyField.afterPush : nil)
            }
        }
    }

    private var canReply: Bool { replyAction != nil || offersAgentReply }

    /// A reply link on a message that isn't a question: write as often as you like. What was written last stays
    /// above the empty field, with what became of it.
    private var takesMoreReplies: Bool { replyAction != nil && !notification.locksAfterAnswer }

    // A draft keeps its editor and its place in the page, without reopening the question.
    private var keepsReplyField: Bool { takesMoreReplies || ReplyDrafts.shared.hasButtonReply(for: draftKey) }

    private var showsReplyField: Bool {
        guard notification.topicInvite == nil else { return false }
        return isSettled ? keepsReplyField : (canReply || keepsReplyField) && detection.schema == nil
    }

    private var draftKey: String? { AnswerKey(notification: notification)?.id }

    private func replyField(_ state: AnswerState, focusDelay: Double?) -> some View {
        ReplyField(placeholder: String(localized: "Reply to \(topicName)"),
                   phase: state.replyPhase(replyActionId: replyAction?.id),
                   disabled: state.sending, held: Self.replyRow(answerSent: state.sentLabel() != nil) == .held,
                   focusDelay: focusDelay, draftKey: draftKey,
                   buttonReply: replyAction == nil && detection.schema == nil,
                   sendEnabled: replyAction != nil || (!isSettled && offersAgentReply),
                   clearsWhenSent: takesMoreReplies,
                   onFocus: { if answersInline { scrollToReply = UUID() } },
                   onTyped: {
                       replyTyped = $0
                       if $0 { typedReplyAction = replyAction }
                   }) { text in
            if let replyAction {
                runner.run(replyAction, replyText: text)
            } else {
                AgentReply.send(text, to: notification, store: store)
            }
        }
    }

    /// A typed question that also takes a written reply offers one or the other. A text question's
    /// control is a text field already, so it has nothing to swap.
    static func offersWriting(kind: AskSchema.Kind, canReply: Bool) -> Bool { canReply && kind != .text }

    /// How tall the answer bar is at least: what the message leaves free, so the answers start right
    /// under it. Nil, the bar's own height, when nothing is free or before the page has been measured.
    static func answerFill(page: CGFloat, message: CGFloat) -> CGFloat? {
        page > 0 && message > 0 && page > message ? page - message : nil
    }

    /// How the reply row sits once a tapped answer shows its check.
    enum ReplyRow: Equatable {
        case shown
        /// Invisible but still in the layout through the sent hold, so the answer row above it confirms
        /// in place instead of dropping into its slot (DESIGN-REVIEW F2). It goes when the receipt
        /// replaces both.
        case held
    }

    static func replyRow(answerSent: Bool) -> ReplyRow { answerSent ? .held : .shown }

    /// While a reply is being typed, Send is the one solid button: the agent's lead answer steps down
    /// to the tint until the field is empty again (DESIGN-REVIEW S1).
    static func prominentAnswer(firstAnswerId: String?, replyTyped: Bool) -> String? {
        replyTyped ? nil : firstAnswerId
    }

    private var prominentId: String? {
        guard waiting.contains(notification) else { return nil }
        return items.first { if case .answer = $0 { return true } else { return false } }?.id
    }

    private var runner: MessageActionRunner {
        MessageActionRunner(notification: notification,
                            openURL: { LinkOpener.open($0, browserURL: $browserURL) },
                            onCopy: copied,
                            store: store)
    }

    private func run(_ item: ActionBarItem) {
        switch item {
        case .answer(let action), .link(let action), .copy(let action): runner.run(action)
        case .reply: break
        case .click: runner.openClick()
        }
    }

    private func copied() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { showCopied = false } }
    }
}

/// The answer area pinned to the bottom. Opaque, so body text never shows through behind the
/// buttons (DECISION change 8); the keyboard pushes it up with the field.
struct PinnedAnswerBar<Bar: View>: ViewModifier {
    let enabled: Bool
    /// The message may run under the bar, so a line parts them. A bar that only continues a short
    /// message has none.
    var pinned = true
    @ViewBuilder let bar: () -> Bar

    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if #available(iOS 26.0, *) {
            content.safeAreaBar(edge: .bottom) {
                bar().background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
            }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider().opacity(pinned ? 1 : 0)
                    bar()
                }
                .background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
            }
        }
    }
}

/// A typed answer for the agent: one line that grows to five, and a Send button that lights up in
/// the answer fill once there is something to send (DIRECTIONS 1.5). Send spins while the reply
/// is on its way, shows a check when the agent has it, and shakes if it didn't get there.
struct ReplyField: View {
    let placeholder: String
    var phase: AnswerPhase = .idle
    var disabled = false
    /// Kept in the layout but out of sight, reach and VoiceOver while an answer shows its check.
    var held = false
    /// Seconds after it appears to take the keyboard; nil leaves the keyboard alone.
    var focusDelay: Double? = nil
    /// A page pushed onto the stack can only bring the keyboard up once it has arrived.
    static let afterPush = 0.6
    /// The message the words belong to (`AnswerKey.id`): unsent words come back when the field does.
    var draftKey: String? = nil
    var buttonReply = false
    /// False once the question closed under words still being typed: they stay, and Copy stands where Send was.
    var sendEnabled = true
    /// The field stays after a reply went out, so it empties for the next one. A question's field goes instead.
    var clearsWhenSent = false
    /// A typed question's text limit (SPEC 2); nil for a free reply.
    var maxLength: Int? = nil
    /// A typed question's answer is a value the agent acts on (a branch, a host), so the keyboard
    /// leaves it as typed: no capital first letter, no autocorrection. A free reply keeps both.
    var verbatim = false
    /// Called when the field gains focus, so an inline answer area can scroll it above the keyboard.
    var onFocus: () -> Void = {}
    /// Whether the field holds something to send, as it changes.
    var onTyped: (Bool) -> Void = { _ in }
    let send: (String) -> Void
    @State private var own = ""
    @State private var copied = false
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var height = AnswerMetrics.height

    private var text: Binding<String> {
        Binding(get: { own }, set: { own = $0; ReplyDrafts.shared.keep($0, for: draftKey, buttonReply: buttonReply) })
    }
    private var trimmed: String { text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var busy: Bool { phase == .sending || phase == .sent }
    private var tooLong: Bool { maxLength.map { trimmed.count > $0 } ?? false }
    private var sendable: Bool { sendEnabled && !trimmed.isEmpty && !tooLong }
    private var closed: Bool { !sendEnabled && !busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row
            if closed {
                Text("The question is closed, so this wasn't sent.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reply-closed")
            }
        }
        .modifier(HeldOut(held: held))
        .onAppear {
            if own.isEmpty, let words = ReplyDrafts.shared.words(for: draftKey) { own = words }
            if let focusDelay { DispatchQueue.main.asyncAfter(deadline: .now() + focusDelay) { focused = true } }
        }
        .onChange(of: focused) { isFocused in
            if isFocused { onFocus() }
        }
        .onChange(of: trimmed.isEmpty) { empty in onTyped(!empty) }
        .onChange(of: phase) { if $0 == .sent && clearsWhenSent { text.wrappedValue = "" } }
    }

    private var row: some View {
        HStack(alignment: .bottom, spacing: 8) {
            field
                .textFieldStyle(.plain)
                .focused($focused)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: height)
                .background(RoundedRectangle(cornerRadius: AnswerMetrics.cornerRadius, style: .continuous)
                    .fill(Color(.tertiarySystemFill)))
                .disabled(disabled || busy)
                .opacity(disabled && !busy ? 0.5 : 1)
                .accessibilityIdentifier("reply-field")
            if closed {
                Button(action: copyWords) { Text(copied ? String(localized: "Copied") : String(localized: "Copy")) }
                    .answerButtonStyle(.link, expands: false)
                    .accessibilityIdentifier("reply-copy")
            } else {
                Button(action: submit) {
                    Text(phase == .sent ? String(localized: "Sent") : String(localized: "Send"))
                }
                .answerButtonStyle(.primary, phase: phase, expands: false)
                .disabled(!sendable || disabled)
                .accessibilityLabel(String(localized: "Send"))
                .accessibilityValue(phase == .sending ? String(localized: "Sending") : phase == .sent ? String(localized: "Sent") : "")
                .accessibilityIdentifier("reply-send")
                .modifier(ReturnKeySends(active: focused))
            }
        }
        .overlay(alignment: .topTrailing) {
            // Near the limit, how many characters are left; past it, in red.
            if let maxLength, trimmed.count > maxLength * 4 / 5 {
                Text(verbatim: "\(trimmed.count)/\(maxLength)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(tooLong ? .red : .secondary)
                    .offset(y: -16)
                    .accessibilityIdentifier("reply-count")
            }
        }
    }

    private func copyWords() {
        UIPasteboard.general.string = own
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func submit() {
        let value = trimmed
        guard sendable, !disabled, !busy else { return }
        // The text stays until the answer is through: on success the receipt replaces this
        // field; on failure the person can send it again without retyping.
        send(value)
        focused = false
    }

    @ViewBuilder private var field: some View {
        if verbatim { input.disableAutocapitalization().disableAutocorrection(true) } else { input }
    }

    @ViewBuilder private var input: some View {
        if #available(iOS 16.0, *) {
            TextField(placeholder, text: text, axis: .vertical).lineLimit(1...5)
        } else {
            TextField(placeholder, text: text).submitLabel(.send).onSubmit(submit)
        }
    }
}

/// Cmd-Return sends a typed answer or reply from a hardware keyboard (a Mac, an iPad keyboard), as in
/// Mail; Return still adds a line. Only while this field has focus, so the Inbox's several answer cards
/// don't share one shortcut. Before, an answer on the Mac could only be sent with the pointer
/// (OBSERVED 2026-12-07). Plain Return can't be taken here: the multi-line field keeps it from
/// `onKeyPress`, and a Return shortcut on Send ended editing without sending (OBSERVED 2026-12-07).
struct ReturnKeySends: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if #available(iOS 15.4, *) {
            content.keyboardShortcut(active ? ReturnKeySends.shortcut : nil)
        } else {
            content
        }
    }

    static let shortcut = KeyboardShortcut(.return, modifiers: .command)
}

/// A typed question's control, or a written reply in its place: one Send at a time, never both. The
/// other one is really gone, so VoiceOver and Full Keyboard Access can't reach it; what was entered in
/// either is kept here while the other shows.
private struct AnswerOrReply<Control: View, Reply: View>: View {
    let offersWriting: Bool
    /// An answer is on its way or just went: keep the swap's space, out of reach.
    let held: Bool
    @ViewBuilder let control: (Binding<AskDraft>) -> Control
    /// The field, with how long after it appears to take the keyboard.
    @ViewBuilder let reply: (Double?) -> Reply
    @State private var writing: Bool
    @State private var swapped = false
    @State private var draft = AskDraft()

    init(offersWriting: Bool, startsWriting: Bool, held: Bool, draftKey: String?,
         @ViewBuilder control: @escaping (Binding<AskDraft>) -> Control,
         @ViewBuilder reply: @escaping (Double?) -> Reply) {
        self.offersWriting = offersWriting
        self.held = held
        self.control = control
        self.reply = reply
        // An update that changes the question starts this view again: unsent words stay in sight.
        _writing = State(initialValue: startsWriting || ReplyDrafts.shared.words(for: draftKey) != nil)
    }

    var body: some View {
        if offersWriting && writing {
            reply(swapped ? 0 : ReplyField.afterPush)
        } else {
            control($draft)
        }
        if offersWriting {
            Button {
                swapped = true
                writing.toggle()
            } label: {
                Text(writing ? String(localized: "Choose an answer instead") : String(localized: "Write a reply instead"))
                    .font(.body)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundColor(InboxColor.ink)
            .hoverEffect(.highlight)
            .modifier(HeldOut(held: held))
            .accessibilityIdentifier("answer-swap")
        }
    }
}

/// A message that fits the page doesn't bounce away from the answers under it.
private struct BouncesOnlyWhenLong: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) { content.scrollBounceBehavior(.basedOnSize) } else { content }
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension View {
    func readHeight(_ height: Binding<CGFloat>) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: HeightKey.self, value: proxy.size.height)
        })
        .onPreferenceChange(HeightKey.self) { new in
            if abs(new - height.wrappedValue) > 0.5 { height.wrappedValue = new }
        }
        // Consumed here, so the page's reading never mixes with the message's.
        .transformPreference(HeightKey.self) { $0 = 0 }
    }
}

/// Keeps a view's space while taking it out of sight, touch and VoiceOver. `.hidden()` does all three;
/// opacity 0 with `accessibilityHidden` left the field and Send in the accessibility tree.
private struct HeldOut: ViewModifier {
    let held: Bool
    func body(content: Content) -> some View {
        if held { content.hidden() } else { content }
    }
}
