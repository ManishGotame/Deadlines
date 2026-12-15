import SwiftUI
import EventKit
import AppKit
import ServiceManagement

// MARK: - App

@main
struct DeadlinesApp: App {
    @StateObject private var store = DeadlineStore()

    var body: some Scene {
        MenuBarExtra {
            DeadlineListView()
                .environmentObject(store)
        } label: {
            let title = store.menuBarTitle
            if title.isEmpty {
                Image(systemName: "calendar.badge.clock")
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "calendar.badge.clock")
                    Text(title)
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Model

struct Deadline: Identifiable, Hashable {
    let id: String          // unique per occurrence (recurring events get one per date)
    let eventID: String     // EventKit identifier, used to open the event in Calendar
    let title: String
    let date: Date
    let isAllDay: Bool
    let calendarName: String
    let color: Color
    var isReminder = false
}

enum AccessState { case unknown, granted, denied }

enum Bucket: String, CaseIterable {
    case overdue = "Overdue"
    case today = "Today"
    case tomorrow = "Tomorrow"
    case week = "Next 7 days"
    case later = "Later"
}

private enum Keys {
    static let selected = "selectedCalendarIDs"
    static let daysAhead = "daysAhead"
    static let showOverdue = "showOverdue"
    static let showTitle = "showTitleInMenuBar"
    static let done = "doneIDs"
    static let didSetup = "didFirstRunSetup"
}

// MARK: - Store

@MainActor
final class DeadlineStore: ObservableObject {
    private let eventStore = EKEventStore()
    private let defaults = UserDefaults.standard
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    @Published private(set) var access: AccessState = .unknown
    @Published private(set) var items: [Deadline] = []
    @Published private(set) var calendars: [EKCalendar] = []
    @Published private(set) var reminderLists: [EKCalendar] = []
    private var remindersGranted = false
    private var loadToken = 0
    @Published private(set) var isRefreshing = false
    @Published private(set) var now = Date()
    @Published private(set) var doneIDs: Set<String>

    /// nil means "all calendars" (including ones added later).
    @Published var selectedCalendarIDs: Set<String>? {
        didSet {
            if let ids = selectedCalendarIDs { defaults.set(Array(ids), forKey: Keys.selected) }
            else { defaults.removeObject(forKey: Keys.selected) }
            reload()
        }
    }
    @Published var daysAhead: Int {
        didSet { defaults.set(daysAhead, forKey: Keys.daysAhead); reload() }
    }
    @Published var showOverdue: Bool {
        didSet { defaults.set(showOverdue, forKey: Keys.showOverdue); reload() }
    }
    @Published var showTitleInMenuBar: Bool {
        didSet { defaults.set(showTitleInMenuBar, forKey: Keys.showTitle) }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Deadlines: launch-at-login change failed: \(error)")
            }
        }
    }

    init() {
        if let ids = defaults.stringArray(forKey: Keys.selected) {
            selectedCalendarIDs = Set(ids)
        } else {
            selectedCalendarIDs = nil
        }
        let savedDays = defaults.integer(forKey: Keys.daysAhead)
        daysAhead = savedDays > 0 ? savedDays : 30
        showOverdue = defaults.object(forKey: Keys.showOverdue) as? Bool ?? true
        showTitleInMenuBar = defaults.object(forKey: Keys.showTitle) as? Bool ?? true
        doneIDs = Set(defaults.stringArray(forKey: Keys.done) ?? [])

        // Refresh whenever anything changes in Calendar (including iCloud/Google sync).
        observers.append(
            NotificationCenter.default.addObserver(
                forName: .EKEventStoreChanged, object: eventStore, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.reload() }
            }
        )
        // Keep countdowns fresh.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }

        Task { await self.checkAccess() }
    }

    // MARK: Access

    func checkAccess() async {
        let status = EKEventStore.authorizationStatus(for: .event)
        switch status {
        case .notDetermined:
            var granted = false
            do {
                if #available(macOS 14.0, *) {
                    granted = try await eventStore.requestFullAccessToEvents()
                } else {
                    granted = try await eventStore.requestAccess(to: .event)
                }
            } catch {
                granted = false
            }
            access = granted ? .granted : .denied
        case .denied, .restricted:
            access = .denied
        default:
            if #available(macOS 14.0, *), status == .writeOnly {
                access = .denied
            } else {
                access = .granted
            }
        }
        if access == .granted {
            applyFirstRunDefaults()
            await checkReminderAccess()
            reload()
        }
    }

    /// Reminders are optional: if denied, only calendars are listed.
    private func checkReminderAccess() async {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .notDetermined:
            if #available(macOS 14.0, *) {
                remindersGranted = (try? await eventStore.requestFullAccessToReminders()) ?? false
            } else {
                remindersGranted = (try? await eventStore.requestAccess(to: .reminder)) ?? false
            }
        case .denied, .restricted:
            remindersGranted = false
        default:
            if #available(macOS 14.0, *) {
                remindersGranted = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
            } else {
                remindersGranted = true
            }
        }
    }

    /// On first launch, if there's a calendar with "deadline" in its name, watch only that one.
    private func applyFirstRunDefaults() {
        guard !defaults.bool(forKey: Keys.didSetup) else { return }
        defaults.set(true, forKey: Keys.didSetup)
        let matches = eventStore.calendars(for: .event)
            .filter { $0.title.localizedCaseInsensitiveContains("deadline") }
        if !matches.isEmpty {
            selectedCalendarIDs = Set(matches.map(\.calendarIdentifier))
        }
    }

    // MARK: Loading

    func reload() {
        now = Date()
        guard access == .granted else { return }
        loadToken += 1
        let token = loadToken
        isRefreshing = true

        calendars = eventStore.calendars(for: .event).sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        reminderLists = remindersGranted
            ? eventStore.calendars(for: .reminder).sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            : []
        let chosen = calendars.filter { isSelected($0) }
        let chosenLists = reminderLists.filter { isSelected($0) }

        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let start = showOverdue ? cal.date(byAdding: .day, value: -14, to: today)! : today
        let end = cal.date(byAdding: .day, value: daysAhead + 1, to: today)!

        var seen = Set<String>()
        // Passing an empty array to EventKit means "all calendars", so skip the query instead.
        let events = chosen.isEmpty ? [] : eventStore.events(matching:
            eventStore.predicateForEvents(withStart: start, end: end, calendars: chosen))
        let eventItems = events
            .compactMap { ev -> Deadline? in
                guard let startDate = ev.startDate, startDate >= start else { return nil }
                let id = "\(ev.calendarItemIdentifier)|\(Int(startDate.timeIntervalSince1970))"
                guard !doneIDs.contains(id), seen.insert(id).inserted else { return nil }
                let color = ev.calendar?.cgColor.map { Color(cgColor: $0) } ?? .gray
                let item = Deadline(
                    id: id,
                    eventID: ev.eventIdentifier ?? "",
                    title: (ev.title?.isEmpty == false ? ev.title! : "Untitled"),
                    date: startDate,
                    isAllDay: ev.isAllDay,
                    calendarName: ev.calendar?.title ?? "",
                    color: color
                )
                if !showOverdue && isOverdue(item) { return nil }
                return item
            }
        guard !chosenLists.isEmpty else { finishReload(eventItems, token: token); return }
        let predicate = eventStore.predicateForIncompleteReminders(
            withDueDateStarting: start, ending: end, calendars: chosenLists)
        eventStore.fetchReminders(matching: predicate) { [weak self] reminders in
            // Extract values off the EK objects here; they aren't Sendable.
            let fetched: [Deadline] = (reminders ?? []).compactMap { r in
                guard let comps = r.dueDateComponents,
                      let due = Calendar.current.date(from: comps) else { return nil }
                return Deadline(
                    id: "\(r.calendarItemIdentifier)|\(Int(due.timeIntervalSince1970))",
                    eventID: r.calendarItemIdentifier,
                    title: (r.title?.isEmpty == false ? r.title! : "Untitled"),
                    date: due,
                    isAllDay: comps.hour == nil,
                    calendarName: r.calendar?.title ?? "",
                    color: r.calendar?.cgColor.map { Color(cgColor: $0) } ?? .gray,
                    isReminder: true
                )
            }
            Task { @MainActor in
                guard let self, token == self.loadToken else { return }
                let extra = fetched.filter {
                    !self.doneIDs.contains($0.id) && (self.showOverdue || !self.isOverdue($0))
                }
                self.finishReload(eventItems + extra, token: token)
            }
        }
    }

    /// Swap in the new list in one go (only if it changed), and keep the spinner up briefly so it doesn't just flash.
    private func finishReload(_ new: [Deadline], token: Int) {
        let sorted = new.sorted { $0.date < $1.date }
        if sorted != items { items = sorted }
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            if token == loadToken { isRefreshing = false }
        }
    }

    // MARK: Calendars

    func isSelected(_ c: EKCalendar) -> Bool {
        selectedCalendarIDs?.contains(c.calendarIdentifier) ?? true
    }

    func toggle(_ c: EKCalendar) {
        var set = selectedCalendarIDs ?? Set((calendars + reminderLists).map(\.calendarIdentifier))
        if set.contains(c.calendarIdentifier) { set.remove(c.calendarIdentifier) }
        else { set.insert(c.calendarIdentifier) }
        selectedCalendarIDs = set
    }

    // MARK: Done

    /// Reminders get completed for real (syncs to iPhone). Events can't be completed, so they're hidden locally.
    func markDone(_ d: Deadline) {
        items.removeAll { $0.id == d.id }
        if d.isReminder, let r = eventStore.calendarItem(withIdentifier: d.eventID) as? EKReminder {
            r.isCompleted = true
            do { try eventStore.save(r, commit: true); return }
            catch { NSLog("Deadlines: completing reminder failed: \(error)") }
        }
        doneIDs.insert(d.id)
        defaults.set(Array(doneIDs), forKey: Keys.done)
    }

    func restoreDone() {
        doneIDs.removeAll()
        defaults.set([String](), forKey: Keys.done)
        reload()
    }

    // MARK: Actions

    func open(_ d: Deadline) {
        if d.isReminder {
            if let url = URL(string: "x-apple-reminderkit://REMCDReminder/\(d.eventID)"),
               NSWorkspace.shared.open(url) { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Reminders.app"))
            return
        }
        if !d.eventID.isEmpty,
           let encoded = d.eventID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let url = URL(string: "ical://ekevent/\(encoded)?method=show&options=more"),
           NSWorkspace.shared.open(url) {
            return
        }
        openCalendarApp()
    }

    func openCalendarApp() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app"))
    }

    // MARK: Formatting

    private func dayDiff(_ date: Date) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: date)).day ?? 0
    }

    func isOverdue(_ d: Deadline) -> Bool {
        d.isAllDay ? dayDiff(d.date) < 0 : d.date < now
    }

    func bucket(_ d: Deadline) -> Bucket {
        if isOverdue(d) { return .overdue }
        switch dayDiff(d.date) {
        case 0: return .today
        case 1: return .tomorrow
        case 2...7: return .week
        default: return .later
        }
    }

    func relativeLabel(_ d: Deadline) -> String {
        let days = dayDiff(d.date)
        if isOverdue(d) {
            return days < 0 ? "\(-days)d overdue" : "overdue"
        }
        if days == 0 {
            if d.isAllDay { return "today" }
            let mins = max(1, Int(d.date.timeIntervalSince(now) / 60))
            return mins < 60 ? "in \(mins)m" : "in \(mins / 60)h \(mins % 60)m"
        }
        if days == 1 { return "tomorrow" }
        return "in \(days)d"
    }

    func dateLabel(_ d: Deadline) -> String {
        let base = d.isAllDay
            ? d.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
            : d.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
        return d.calendarName.isEmpty ? base : "\(base) · \(d.calendarName)"
    }

    func urgencyColor(_ d: Deadline) -> Color {
        if isOverdue(d) { return .red }
        switch dayDiff(d.date) {
        case ...1: return .orange
        case 2...3: return .yellow
        default: return .secondary
        }
    }

    var overdueCount: Int { items.filter { isOverdue($0) }.count }

    var menuBarTitle: String {
        guard access == .granted, showTitleInMenuBar else { return "" }
        let overdue = overdueCount
        let prefix = overdue > 0 ? "⚠︎\(overdue)" : ""
        guard let next = items.first(where: { !isOverdue($0) }) else { return prefix }
        let days = dayDiff(next.date)
        let short: String
        if days > 0 {
            short = "\(days)d"
        } else if next.isAllDay {
            short = "today"
        } else {
            let mins = max(1, Int(next.date.timeIntervalSince(now) / 60))
            short = mins < 60 ? "\(mins)m" : "\(mins / 60)h"
        }
        return prefix.isEmpty ? short : "\(prefix) · \(short)"
    }
}

// MARK: - Views

struct DeadlineListView: View {
    @EnvironmentObject var store: DeadlineStore
    @State private var showingSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Group {
                switch store.access {
                case .unknown:
                    VStack { ProgressView(); Text("Asking for calendar access…").font(.caption) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .denied:
                    DeniedView()
                case .granted:
                    if showingSettings { SettingsPanel() } else { list }
                }
            }
            .frame(height: 380)
            Divider()
            footer
        }
        .frame(width: 340)
        .onAppear { store.reload() }
    }

    private var header: some View {
        HStack {
            Text("Deadlines").font(.headline)
            if store.access == .granted && !store.items.isEmpty {
                Text("\(store.items.count)")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.2)))
            }
            Spacer()
            Button { store.reload() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Refresh")
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private var list: some View {
        Group {
            if store.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No upcoming deadlines")
                    Text("Next \(store.daysAhead) days, from the calendars chosen in Settings.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Bucket.allCases, id: \.self) { bucket in
                            let rows = store.items.filter { store.bucket($0) == bucket }
                            if !rows.isEmpty {
                                Text(bucket.rawValue.uppercased())
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(bucket == .overdue ? Color.red : Color.secondary)
                                    .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 2)
                                ForEach(rows) { DeadlineRow(item: $0) }
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Button(showingSettings ? "Back" : "Settings") { showingSettings.toggle() }
            // Opacity, not if/else, so the footer layout never shifts.
            ProgressView().controlSize(.small).opacity(store.isRefreshing ? 1 : 0)
            Spacer()
            Button("Open Reminders") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Reminders.app")) }
            Button("Quit") { NSApp.terminate(nil) }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct DeadlineRow: View {
    @EnvironmentObject var store: DeadlineStore
    let item: Deadline
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(item.color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1)
                Text(store.dateLabel(item))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hovering {
                Button { store.markDone(item) } label: { Image(systemName: "checkmark.circle") }
                    .buttonStyle(.borderless)
                    .help(item.isReminder ? "Complete in Reminders" : "Mark as done (hides it from this list)")
            }
            Text(store.relativeLabel(item))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(store.urgencyColor(item))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(hovering ? Color.primary.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { store.open(item) }
        .help("Click to open in Calendar")
    }
}

struct DeniedView: View {
    @EnvironmentObject var store: DeadlineStore

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "calendar.badge.exclamationmark").font(.largeTitle).foregroundStyle(.secondary)
            Text("Calendar access is off").font(.headline)
            Text("Turn on Deadlines in System Settings › Privacy & Security › Calendars (choose Full Access), then click Try again.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Open System Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("Try again") { Task { await store.checkAccess() } }
                .buttonStyle(.borderless)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SettingsPanel: View {
    @EnvironmentObject var store: DeadlineStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Calendars to watch").font(.subheadline.weight(.semibold))
                ForEach(store.calendars, id: \.calendarIdentifier) { calendarToggle($0) }

                if !store.reminderLists.isEmpty {
                    Text("Reminder lists to watch").font(.subheadline.weight(.semibold))
                    ForEach(store.reminderLists, id: \.calendarIdentifier) { calendarToggle($0) }
                }

                Divider()

                Picker("Look ahead", selection: $store.daysAhead) {
                    ForEach([7, 14, 30, 60, 90, 180], id: \.self) { Text("\($0) days").tag($0) }
                }
                Toggle("Show overdue items (last 14 days)", isOn: $store.showOverdue)
                Toggle("Show next deadline in the menu bar", isOn: $store.showTitleInMenuBar)
                Toggle("Launch at login", isOn: $store.launchAtLogin)

                if !store.doneIDs.isEmpty {
                    Button("Restore \(store.doneIDs.count) item(s) marked done") { store.restoreDone() }
                }

                Text("Tip: make a calendar called “Deadlines” in the Calendar app and add your deadlines there. Tick only that calendar above so meetings don’t clutter the list.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
        }
    }

    private func calendarToggle(_ c: EKCalendar) -> some View {
        Toggle(isOn: Binding(get: { store.isSelected(c) }, set: { _ in store.toggle(c) })) {
            HStack(spacing: 6) {
                Circle()
                    .fill(c.cgColor.map { Color(cgColor: $0) } ?? .gray)
                    .frame(width: 8, height: 8)
                Text(c.title).lineLimit(1)
                Text(c.source?.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .toggleStyle(.checkbox)
    }
}
