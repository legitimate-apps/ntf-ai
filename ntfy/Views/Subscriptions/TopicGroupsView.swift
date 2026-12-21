// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

extension Subscription {
    /// What `TopicGroupStore` knows this topic by: its row, like its icon.
    var groupIdentity: String { iconIdentity }
}

extension TopicGroupDisplay {
    var title: String {
        switch self {
        case .none: return String(localized: "None")
        case .chips: return String(localized: "Chips")
        case .sections: return String(localized: "Sections")
        }
    }
}

extension TopicGroupStore {
    var displayBinding: Binding<TopicGroupDisplay> {
        Binding(get: { self.book.display }, set: { display in withAnimation { self.update { $0.display = display } } })
    }

    func put(_ subscription: Subscription, in group: String?) {
        withAnimation { update { $0.put(subscription.groupIdentity, in: group) } }
    }

    func delete(_ group: TopicGroup) {
        withAnimation { update { $0.delete(group.id) } }
        SectionFold.shared.setCollapsed(TopicGroupFold.key(group.id), false)
    }
}

// MARK: - On the Topics screen

/// How the groups show, and the way to edit them. In the Topics toolbar once there is a group.
struct TopicGroupsMenu: View {
    @ObservedObject var groups: TopicGroupStore
    let onEdit: () -> Void

    var body: some View {
        Menu {
            Picker(String(localized: "Show groups as"), selection: groups.displayBinding) {
                ForEach(TopicGroupDisplay.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Button(action: onEdit) { Label(String(localized: "Edit groups"), systemImage: AppSymbol.rename) }
        } label: {
            Image(systemName: AppSymbol.group)
        }
        .accessibilityLabel(String(localized: "Groups"))
        .accessibilityIdentifier("topic-groups-menu")
    }
}

/// "Move to group" in a topic's touch-and-hold menu.
struct MoveToGroupMenu: View {
    @ObservedObject var groups: TopicGroupStore
    let subscription: Subscription
    let onNewGroup: () -> Void

    var body: some View {
        Menu {
            if !groups.book.groups.isEmpty {
                Picker(String(localized: "Move to group"), selection: Binding(
                    get: { groups.book.group(of: subscription.groupIdentity)?.id },
                    set: { groups.put(subscription, in: $0) }
                )) {
                    ForEach(groups.book.groups) { Text($0.name).tag(Optional($0.id)) }
                    Text(String(localized: "None")).tag(String?.none)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Button(action: onNewGroup) { Label(String(localized: "New group"), systemImage: AppSymbol.add) }
        } label: {
            Label(String(localized: "Move to group"), systemImage: AppSymbol.group)
        }
    }
}

/// A group's header among the topics: larger than a topic's name, so it reads as the level above. The whole row folds it.
struct TopicSectionHeader: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let id: String
    let title: String
    let unread: Int
    let waiting: Bool
    let collapsed: Bool

    var body: some View {
        let spoken = FoldHeaderAccessibility(title: title, count: nil, collapsed: collapsed)
        Button {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.3, dampingFraction: 0.9)) { SectionFold.shared.toggle(id) }
        } label: {
            HStack(spacing: 8) {
                name
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                marks
                if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                    .frame(minWidth: 16)
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
            }
            .frame(maxWidth: .infinity, minHeight: FoldHeaderAccessibility.minimumHitHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(MacHoverStyle(shape: RoundedRectangle(cornerRadius: 10, style: .continuous)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken.label)
        .accessibilityValue([unread > 0 ? String(localized: "\(unread) unread") : nil,
                             collapsed && waiting ? String(localized: "Waiting on you") : nil,
                             spoken.value].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(spoken.traits)
        .accessibilityIdentifier(id)
    }

    private var name: some View {
        Text(title).font(.title3.weight(.bold)).foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.leading)
    }

    @ViewBuilder private var marks: some View {
        if collapsed && waiting {
            Image(systemName: "hand.raised.fill").font(.subheadline).foregroundColor(InboxColor.ink)
        }
        if unread > 0 { UnreadBadge(count: unread).fixedSize() }
    }
}

/// The groups as buttons under the title: All, then each group. The one chosen is all the list shows.
struct TopicGroupChips<Topic: Identifiable>: View {
    let chips: [TopicListLayout<Topic>.Chip]
    let selected: String?
    let onSelect: (String?) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { ForEach(chips) { chip($0) } }
                    .padding(.horizontal, 16)
            }
            // A chip cut off at the edge comes fully into view once it is chosen.
            .onChange(of: selected) { id in withAnimation { proxy.scrollTo(id ?? "", anchor: .center) } }
            .onAppear { if let selected { proxy.scrollTo(selected, anchor: .center) } }
        }
    }

    private func chip(_ chip: TopicListLayout<Topic>.Chip) -> some View {
        let isSelected = chip.group?.id == selected
        return Button { onSelect(chip.group?.id) } label: {
            HStack(spacing: 5) {
                Text(chip.group?.name ?? String(localized: "All")).font(.subheadline.weight(.medium))
                if chip.unread > 0 {
                    Text(UnreadBadge.formattedLabel(for: chip.unread)).font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundColor(isSelected ? .white : InboxColor.ink)
                }
            }
            .lineLimit(1)
            .foregroundColor(isSelected ? .white : .primary)
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .frame(minHeight: 36)
            .background(Capsule().fill(isSelected ? Color("BrandControlFill") : Color(.secondarySystemFill)))
            .fixedSize()
        }
        .buttonStyle(MacHoverStyle(shape: Capsule()))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chip.group?.name ?? String(localized: "All"))
        .accessibilityValue(chip.unread > 0 ? String(localized: "\(chip.unread) unread") : "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("topic-chip-\(chip.group?.name ?? "all")")
    }
}

/// Darkens under a press, and under the pointer on a Mac, where the system draws no highlight of its own.
private struct MacHoverStyle<S: Shape>: ButtonStyle {
    let shape: S
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.1 : (hovering ? 0.05 : 0))).allowsHitTesting(false))
            .contentShape(shape)
            .onHover { hovering = AnswerMetrics.drawsHover && $0 }
    }
}

// MARK: - Edit groups

/// Every group, empty ones too: make, reorder, delete, and open one to rename it or tick its topics.
struct TopicGroupsView: View {
    @ObservedObject private var groups = TopicGroupStore.shared
    @StateObject private var topics = TopicsObservable()
    @State private var creating = false
    @State private var deleting: TopicGroup?
    @State private var editMode: EditMode = .inactive

    var body: some View {
        List {
            Section {
                ForEach(groups.book.groups) { group in
                    NavigationLink(destination: TopicGroupView(group: group)) {
                        NameAndDetail(name: group.name, detail: String(localized: "\(count(group)) topics"))
                            .accessibilityElement(children: .combine)
                    }
                    // A destructive swipe optimistically removes the row even if
                    // the alert is cancelled. Only confirmation changes the list.
                    .swipeActions {
                        Button { deleting = group } label: {
                            Label(String(localized: "Delete group"), systemImage: AppSymbol.delete())
                        }
                        .tint(.red)
                    }
                    .contextMenu {
                        Section {
                            moveButton(group, by: -1, title: String(localized: "Move up"), symbol: "arrow.up")
                            moveButton(group, by: 1, title: String(localized: "Move down"), symbol: "arrow.down")
                        }
                        Button(role: .destructive) { deleting = group } label: {
                            Label(String(localized: "Delete group"), systemImage: AppSymbol.delete())
                        }
                    }
                }
                .onMove(perform: Self.dragsToReorder ? { offsets, offset in groups.update { $0.move(from: offsets, to: offset) } } : nil)
                .onDelete { deleting = $0.first.map { groups.book.groups[$0] } }
                Button { creating = true } label: {
                    Label(String(localized: "New group"), systemImage: AppSymbol.add)
                }
                .accessibilityIdentifier("topic-group-new")
            } footer: {
                Text(groups.book.groups.isEmpty
                     ? String(localized: "Put topics that belong together in a group, then show the groups on the Topics screen as sections or chips.") + "\n\n" + TopicGroupCopy.onThisDevice
                     : TopicGroupCopy.onThisDevice)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "Groups"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if !groups.book.groups.isEmpty { EditButton() }
            }
        }
        .environment(\.editMode, $editMode)
        // The Edit button goes with the last group, and would leave the next one in its edit state.
        .onChange(of: groups.book.groups.isEmpty) { if $0 { editMode = .inactive } }
        .sheet(isPresented: $creating) { NewTopicGroupView() }
        .deleteGroupAlert($deleting)
    }

    /// Not on a Mac: there a dragged row of an iPad app's list didn't move, and stayed floating over the app until it was
    /// quit (macOS 27.2, 12-19, in a bare List too). The menu moves it everywhere.
    private static let dragsToReorder = !ProcessInfo.processInfo.isiOSAppOnMac

    @ViewBuilder private func moveButton(_ group: TopicGroup, by step: Int, title: String, symbol: String) -> some View {
        if groups.book.canMove(group.id, by: step) {
            Button { withAnimation { groups.update { $0.move(group.id, by: step) } } } label: { Label(title, systemImage: symbol) }
        }
    }

    private func count(_ group: TopicGroup) -> Int {
        topics.subscriptions.filter { groups.book.members[$0.groupIdentity] == group.id }.count
    }
}

/// One group: its name and the topics in it. Saves as you go.
struct TopicGroupView: View {
    let group: TopicGroup
    @ObservedObject private var groups = TopicGroupStore.shared
    @State private var name = ""
    @State private var loaded = false
    @State private var deleting: TopicGroup?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            TopicGroupNameSection(name: $name, taken: groups.book.isTaken(name, besides: group.id), onSubmit: rename)
            TopicTicksSection(groups: groups, isIn: { groups.book.members[$0] == group.id }, current: group.id) { topic, isIn in
                groups.update { $0.put(topic, in: isIn ? nil : group.id) }
            }
            Section {
                Button(String(localized: "Delete group"), role: .destructive) { deleting = group }
                    .foregroundColor(.red)
                    .accessibilityIdentifier("topic-group-delete")
            }
        }
        .navigationTitle(groups.book.groups.first { $0.id == group.id }?.name ?? group.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if !loaded { name = group.name; loaded = true } }
        .onDisappear(perform: rename)
        .deleteGroupAlert($deleting) { dismiss() }
    }

    private func rename() {
        guard loaded else { return }
        groups.update { $0.rename(group.id, to: name) }
    }
}

/// A new group, with the topics in it. Nothing is made until Create.
struct NewTopicGroupView: View {
    /// The topic it was opened from, ticked already.
    var topic: Subscription?
    @ObservedObject private var groups = TopicGroupStore.shared
    @State private var name = ""
    @State private var ticked: Set<String> = []
    @State private var loaded = false
    @FocusState private var naming: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                TopicGroupNameSection(name: $name, taken: groups.book.isTaken(name)) {}
                    .focused($naming)
                TopicTicksSection(groups: groups, isIn: ticked.contains, current: nil) { topic, isIn in
                    if isIn { ticked.remove(topic) } else { ticked.insert(topic) }
                }
            }
            .navigationTitle(String(localized: "New group"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: create) { ConfirmLabel(title: String(localized: "Create")) }
                        .confirmLook()
                        .disabled(!groups.book.accepts(name))
                        .accessibilityIdentifier("topic-group-create")
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let topic { ticked = [topic.groupIdentity] }
            // A focus asked for while the sheet is still coming up is dropped.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { naming = true }
        }
    }

    private func create() {
        dismiss()
        withAnimation { groups.update { $0.create(name, topics: ticked) } }
    }
}

/// Topic settings > Group.
struct TopicGroupPickerView: View {
    @ObservedObject var subscription: Subscription
    @ObservedObject private var groups = TopicGroupStore.shared
    @State private var creating = false

    var body: some View {
        Form {
            Section {
                choice(String(localized: "None"), nil)
                ForEach(groups.book.groups) { choice($0.name, $0.id) }
            }
            Section {
                Button { creating = true } label: {
                    Label(String(localized: "New group"), systemImage: AppSymbol.add)
                }
                .accessibilityIdentifier("topic-group-new")
            } footer: {
                Text(TopicGroupCopy.onThisDevice)
            }
        }
        .navigationTitle(String(localized: "Group"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $creating) { NewTopicGroupView(topic: subscription) }
    }

    private func choice(_ title: String, _ id: String?) -> some View {
        let chosen = groups.book.group(of: subscription.groupIdentity)?.id == id
        return Button { groups.put(subscription, in: id) } label: {
            HStack {
                Text(title).foregroundColor(.primary)
                Spacer(minLength: 8)
                if chosen {
                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundColor(.accentColor)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A name with a detail at the end of its line, or under it at the accessibility text sizes, where one line breaks words.
private struct NameAndDetail: View {
    let name: String
    let detail: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundColor(.primary)
                if let detail { Text(detail).font(.subheadline).foregroundColor(.secondary) }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 12) {
                Text(name).foregroundColor(.primary)
                Spacer(minLength: 8)
                if let detail { Text(detail).font(.subheadline).foregroundColor(.secondary).lineLimit(1) }
            }
        }
    }
}

enum TopicGroupCopy {
    static var onThisDevice: String { String(localized: "Groups stay on this device.") }
}

private struct TopicGroupNameSection: View {
    @Binding var name: String
    let taken: Bool
    let onSubmit: () -> Void

    var body: some View {
        Section {
            TextField(String(localized: "Group name"), text: $name)
                .submitLabel(.done)
                .onSubmit(onSubmit)
                .accessibilityIdentifier("topic-group-name")
        } footer: {
            if taken { Text(String(localized: "You already have a group with this name.")).foregroundColor(InboxColor.warning) }
        }
    }
}

/// Every topic with a tick, so a whole group is filled in one visit. One that is in another group says which, and moves here.
private struct TopicTicksSection: View {
    @ObservedObject var groups: TopicGroupStore
    @StateObject private var topics = TopicsObservable()
    let isIn: (String) -> Bool
    /// The group being edited, which a topic's row needn't name.
    let current: String?
    let onToggle: (_ topic: String, _ isIn: Bool) -> Void

    var body: some View {
        Section(header: Text(String(localized: "Topics"))) {
            ForEach(sorted) { row($0) }
        }
    }

    private var sorted: [Subscription] {
        topics.subscriptions.sorted { $0.shortDisplayName().localizedCaseInsensitiveCompare($1.shortDisplayName()) == .orderedAscending }
    }

    private func row(_ subscription: Subscription) -> some View {
        let identity = subscription.groupIdentity
        let ticked = isIn(identity)
        let other = groups.book.group(of: identity).flatMap { $0.id == current ? nil : $0.name }
        return Button { onToggle(identity, ticked) } label: {
            HStack(spacing: 12) {
                TopicAvatar(name: subscription.shortDisplayName(), address: subscription.urlString(),
                            subscriptionIdentity: subscription.iconIdentity, size: 28)
                NameAndDetail(name: subscription.shortDisplayName(), detail: other)
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle").imageScale(.large)
                    .foregroundColor(ticked ? .accentColor : Color(.tertiaryLabel))
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(ticked ? .isSelected : [])
    }
}

private extension View {
    /// Says that nothing is unsubscribed before a group goes.
    func deleteGroupAlert(_ group: Binding<TopicGroup?>, then: @escaping () -> Void = {}) -> some View {
        background(GroupDeletionPrompt(group: group, then: then))
    }
}

/// On a keyboard, Return must never delete. On iPhone and iPad it presses Delete unless Cancel is the
/// preferred action. On the Mac it does nothing by itself, and making Cancel preferred gives that button
/// Return in place of Escape, so Escape no longer closed the question (macOS 27, 2026-12-21).
struct GroupDeletionPrompt: UIViewControllerRepresentable {
    @Binding var group: TopicGroup?
    let then: () -> Void

    final class Host: UIViewController {
        var pending: String?
    }

    func makeUIViewController(context: Context) -> Host { Host() }

    func updateUIViewController(_ host: Host, context: Context) {
        guard let chosen = group else { host.pending = nil; return }
        guard host.pending != chosen.id else { return }
        host.pending = chosen.id
        // A context menu may still be dismissing when its action runs.
        DispatchQueue.main.async { [weak host] in
            if let host { present(chosen, from: host, attemptsLeft: 20) }
        }
    }

    private func present(_ chosen: TopicGroup, from host: Host, attemptsLeft: Int) {
        guard host.pending == chosen.id, group?.id == chosen.id else { return }
        if host.viewIfLoaded?.window != nil, host.presentedViewController == nil,
           host.transitionCoordinator == nil, !host.isBeingDismissed {
            let alert = Self.alert(for: chosen, cancel: { group = nil }, delete: {
                group = nil
                TopicGroupStore.shared.delete(chosen)
                then()
            })
            host.present(alert, animated: true)
            if alert.presentingViewController != nil { return }
        }

        guard attemptsLeft > 1 else {
            host.pending = nil
            group = nil
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak host] in
            if let host { present(chosen, from: host, attemptsLeft: attemptsLeft - 1) }
        }
    }

    static func alert(for group: TopicGroup, onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
                      cancel: @escaping () -> Void, delete: @escaping () -> Void) -> UIAlertController {
        let alert = UIAlertController(title: String(localized: "Delete \(group.name)?"),
                                      message: String(localized: "Its topics stay, and aren't in a group any more. Nothing is unsubscribed."),
                                      preferredStyle: .alert)
        let safe = UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in cancel() }
        alert.addAction(safe)
        alert.addAction(UIAlertAction(title: String(localized: "Delete group"), style: .destructive) { _ in delete() })
        // The filled preferred action uses white type even in dark mode.
        if #available(iOS 26, *) {
            alert.view.tintColor = UIColor(named: "AccentColor")?.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        }
        if !onMac { alert.preferredAction = safe }
        return alert
    }
}
