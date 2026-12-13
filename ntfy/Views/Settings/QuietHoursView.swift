// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

extension QuietHours {
    /// Settings' value: off, or the hours. Equal times silence the whole day, so they aren't shown as a range.
    var summary: String {
        guard enabled, !days.isEmpty else { return String(localized: "Off") }
        guard start != end else { return String(localized: "On") }
        return "\(Self.clock(start))–\(Self.clock(end))"
    }

    static func clock(_ minutes: Int) -> String {
        Calendar.current.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: minutes / 60, minute: minutes % 60))?
            .formatted(date: .omitted, time: .shortened) ?? ""
    }
}

struct QuietHoursView: View {
    @EnvironmentObject private var store: Store
    @State private var schedule = QuietHours.load()
    private var weekdays: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    var body: some View {
        Form {
            Section(footer: Text(String(localized: "Messages still arrive, without sound or banners."))) {
                Toggle(String(localized: "Enable quiet hours"), isOn: $schedule.enabled.animation())
            }
            if schedule.enabled {
                times
                exceptions
            }
        }
        .navigationTitle(String(localized: "Quiet hours"))
        .navigationBarTitleDisplayMode(.inline)
        // Left open here while a topic was allowed in its own settings: saving the old copy would undo that.
        .onAppear { schedule = QuietHours.load() }
        .onChange(of: schedule) { value in
            value.save()
            QuietTopicAlerts.shared.refreshQuietHours()
        }
    }

    private var times: some View {
        Section {
            DatePicker(String(localized: "Start time"), selection: time(\QuietHours.start), displayedComponents: .hourAndMinute)
            DatePicker(String(localized: "End time"), selection: time(\QuietHours.end), displayedComponents: .hourAndMinute)
            VStack(alignment: .leading, spacing: 6) {
                // A night belongs to the day it starts on: Monday 22:00 to Tuesday 7:00 is Monday.
                Text(String(localized: "Starts on"))
                HStack(spacing: 4) {
                    ForEach(weekdays, id: \.self) { day in
                        DayButton(day: day, isOn: schedule.days.contains(day)) {
                            if schedule.days.contains(day) {
                                schedule.days.removeAll { $0 == day }
                            } else {
                                schedule.days.append(day)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        } footer: {
            if schedule.days.isEmpty {
                Text(String(localized: "Pick at least one day, or quiet hours never start."))
            } else if schedule.start == schedule.end {
                Text(String(localized: "The same start and end time means the whole day."))
            }
        }
    }

    private var exceptions: some View {
        Section {
            Toggle(String(localized: "Allow priority 5"), isOn: $schedule.allowUrgent)
            NavigationLink(String(localized: "Allowed topics")) { allowedTopics }
        }
    }

    private var allowedTopics: some View {
        List {
            ForEach(store.getSubscriptions() ?? [], id: \.objectID) { subscription in
                let identity = topicUrl(baseUrl: normalizeBaseUrl(subscription.baseUrl!), topic: subscription.topic!)
                Toggle(isOn: Binding(get: { schedule.allows(subscription) }, set: { schedule.setAllowed($0, subscription) })) {
                    VStack(alignment: .leading) {
                        Text(subscription.shortDisplayName())
                        Text(shortUrl(url: HostedServer.publicURL(identity))).font(.caption).foregroundColor(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationTitle(String(localized: "Allowed topics"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func time(_ key: WritableKeyPath<QuietHours, Int>) -> Binding<Date> {
        Binding(get: {
            let minutes = schedule[keyPath: key]
            return Calendar.current.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: minutes / 60, minute: minutes % 60))!
        }, set: {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
            schedule[keyPath: key] = parts.hour! * 60 + parts.minute!
        })
    }
}

/// One weekday as a round letter, on or off. Seven fit across the smallest iPhone.
private struct DayButton: View {
    let day: Int
    let isOn: Bool
    let toggle: () -> Void

    private var name: String { Calendar.current.weekdaySymbols[day - 1] }

    var body: some View {
        Button(action: toggle) {
            Text(Calendar.current.veryShortStandaloneWeekdaySymbols[day - 1])
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .foregroundColor(isOn ? AnswerColor.label : Color(.label))
                .frame(maxWidth: 40, minHeight: 40, maxHeight: 40)
                .background(Circle().fill(isOn ? AnswerColor.fill : Color(.tertiarySystemFill)))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityShowsLargeContentViewer { Text(name) }
        .accessibilityIdentifier("quiet-day-\(day)")
    }
}
