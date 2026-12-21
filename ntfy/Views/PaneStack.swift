// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// Which of the two an iPad window shows: the list with what it opened beside it, or the iPhone's one column.
enum PaneLayout {
    /// The Mac runs the iPad app but keeps one column, as before 1.41: two felt worse there (operator, 2026-12-15).
    /// A big iPhone on its side is a regular width too, but too short for two panes to help.
    static func isTwo(_ width: UserInterfaceSizeClass?, idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom,
                      onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        guard #available(iOS 16.0, *) else { return false }
        return idiom == .pad && !onMac && width == .regular
    }
}

/// A tab's navigation. With `two`, `list` stays on the left and `detail` has a stack of its own on the right, made
/// anew whenever `showing` changes; otherwise `list` is the root of one stack and opens pages itself.
/// `two` comes from outside: inside the list pane the size class is always compact.
struct PaneStack<List: View, Detail: View>: View {
    let two: Bool
    let showing: AnyHashable
    /// What a list of cards sits on, instead of a plain list.
    var grouped = false
    @ViewBuilder let list: List
    @ViewBuilder let detail: Detail

    var body: some View {
        if #available(iOS 16.0, *), two {
            NavigationSplitView(columnVisibility: .constant(.all)) {
                list
                    // The list is content, so it keeps the page's own background instead of the sidebar's grey.
                    .scrollContentBackground(.hidden)
                    .background(Color(grouped ? .systemGroupedBackground : .systemBackground).ignoresSafeArea())
                    .background(TabInsetRefresh())
                    .overlay(alignment: .trailing) { Color(.separator).frame(width: 0.5).ignoresSafeArea() }
                    .environment(\.isListPane, true)
                    .modifier(NoSidebarToggle())
                    .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 400)
            } detail: {
                NavigationStack { detail.readableColumnStack() }
                    .id(showing)
                    .environment(\.isDetailPane, true)
            }
            .navigationSplitViewStyle(.balanced)
            // Up behind the tab bar, like one column.
            .ignoresSafeArea(.container)
        } else {
            NavigationView { list.readableColumnStack() }
                .navigationViewStyle(StackNavigationViewStyle())
        }
    }
}

/// UIKit measures a tab before its two panes are in it, takes it for a page without a navigation bar and starts it a
/// tab bar's height too low (iPadOS 26). It measures again only when the tab's own insets change, so this changes them,
/// from inside the list so it happens before the list lays out its rows.
private struct TabInsetRefresh: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ view: UIView, context: Context) {}

    private final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            let controllers = sequence(first: next, next: { $0?.next }).lazy.compactMap { $0 as? UIViewController }
            guard let tab = controllers.first(where: { $0.parent is UITabBarController }) else { return }
            let top = tab.additionalSafeAreaInsets.top
            tab.additionalSafeAreaInsets.top = top + 1
            tab.additionalSafeAreaInsets.top = top
        }
    }
}

/// The list is the only way around a tab, so it can't be hidden.
private struct NoSidebarToggle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) { content.toolbar(removing: .sidebarToggle) } else { content }
    }
}

private struct IsDetailPaneKey: EnvironmentKey { static let defaultValue = false }
private struct IsListPaneKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True on the right of two panes, where the stack is a `NavigationStack`.
    var isDetailPane: Bool {
        get { self[IsDetailPaneKey.self] }
        set { self[IsDetailPaneKey.self] = newValue }
    }

    /// True on the left of two panes, where a row opens beside the list and so has no chevron.
    var isListPane: Bool {
        get { self[IsListPaneKey.self] }
        set { self[IsListPaneKey.self] = newValue }
    }
}

/// The right pane before anything is chosen.
struct PanePlaceholder: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 44)).accessibilityHidden(true)
            Text(text).font(.title3)
        }
        .foregroundColor(.secondary)
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pane-placeholder")
    }
}

extension View {
    /// The open row: a neutral grey, since the accent green under text doesn't read.
    func paneRow(selected: Bool) -> some View {
        listRowBackground(selected ? RowFill(.openRow) : nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// `paneRow` for a list that can also be one column. There the page covers the row, and its grey fades once the person
    /// is back, as the system's does (1.46). A row background is drawn once and never redrawn while it stays, so the grey
    /// sits behind the row's content instead, out to the row's edges (`insets`: the row's own). `grey` is nil for every
    /// other row.
    func openedRow(selected: Bool, twoPanes: Bool, grey: OpenedRowGrey?, insets: EdgeInsets) -> some View {
        background(twoPanes ? nil : grey?.padding(EdgeInsets(top: -insets.top, leading: -insets.leading,
                                                               bottom: -insets.bottom, trailing: -insets.trailing)))
            .listRowBackground(twoPanes && selected ? RowFill(.openRow) : nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// List can retain the original rendering of a SwiftUI row background across
/// appearance changes. Let UIKit update the fill with the cell's traits.
struct RowFill: UIViewRepresentable {
    let color: UIColor

    init(_ color: UIColor) { self.color = color }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        view.backgroundColor = color
    }
}

private extension UIColor {
    static let openRow = UIColor { $0.userInterfaceStyle == .dark ? .systemGray4 : .systemGray5 }
}

/// The open row's grey in one column, drawn frame by frame from when its fade started (nil: lit). An animation of the
/// list's state didn't reach it.
struct OpenedRowGrey: View {
    static let fade = 0.35
    let fadeStart: Date?

    var body: some View {
        if let fadeStart {
            TimelineView(.animation) { context in
                let done = min(1, max(0, context.date.timeIntervalSince(fadeStart) / Self.fade))
                Color(.openRow).opacity(1 - done * (2 - done)) // ease out
            }
        } else {
            Color(.openRow)
        }
    }
}

/// A card in the left pane: the page's own white, not the sidebar's grey.
struct PaneCard: ViewModifier {
    var selected = false
    @Environment(\.isListPane) private var isListPane

    func body(content: Content) -> some View {
        content
            .listRowBackground(isListPane ? fill : nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var fill: some View {
        if selected {
            RowFill(.openRow)
        } else {
            // SwiftUI supplies the page's grouped colour here. UIKit uses the sidebar's tint.
            Color(.secondarySystemGroupedBackground)
        }
    }
}

/// The whole row opens its page, beside the list or on top of it.
struct PaneRowTap: ViewModifier {
    let open: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            .accessibilityAddTraits(.isButton)
    }
}

/// Which row is open as the list changes. Rows are in the order they show, each once.
enum PaneSelection {
    /// The row that takes a removed one's place: the next one down, else the nearest above.
    static func replacement<ID: Hashable>(for removed: ID, in old: [ID], now: [ID]) -> ID? {
        let left = Set(now)
        guard let index = old.firstIndex(of: removed) else { return now.first }
        return old[(index + 1)...].first(where: left.contains) ?? old[..<index].last(where: left.contains) ?? now.first
    }

    /// One row up or down; from nowhere, the first row. Nil at either end.
    static func moved<ID: Equatable>(from current: ID?, by step: Int, in rows: [ID]) -> ID? {
        guard let current, let index = rows.firstIndex(of: current) else { return rows.first }
        return rows.indices.contains(index + step) ? rows[index + step] : nil
    }
}

/// A Mac's or an iPad keyboard's way through a list of messages: up and down, and Command-Delete. The keys belong to
/// the text while someone types, and to a sheet or a question while one is open.
struct PaneKeys: ViewModifier {
    let enabled: Bool
    let move: (Int) -> Void
    let delete: () -> Void
    /// Another tab's list stays alive behind this one.
    @State private var onScreen = false

    func body(content: Content) -> some View {
        content
            .background(Group {
                if enabled && onScreen {
                    VStack {
                        Button(String(localized: "Previous message")) { act { move(-1) } }
                            .keyboardShortcut(.upArrow, modifiers: [])
                        Button(String(localized: "Next message")) { act { move(1) } }
                            .keyboardShortcut(.downArrow, modifiers: [])
                        Button(String(localized: "Delete")) { act(delete) }
                            .keyboardShortcut(.delete, modifiers: .command)
                    }
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                }
            })
            .onAppear { onScreen = true }
            .onDisappear { onScreen = false }
    }

    private func act(_ action: () -> Void) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard !FeedbackCenter.editingText(),
              windows.first(where: \.isKeyWindow)?.rootViewController?.presentedViewController == nil else { return }
        action()
    }
}
