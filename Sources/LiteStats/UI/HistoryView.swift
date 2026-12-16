import LiteStatsCore
import SwiftUI

extension HistoryMetric {
    var color: Color {
        switch self {
        case .cpu: .teal
        case .memory: .purple
        case .network: .blue
        }
    }
    var icon: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .network: "arrow.up.arrow.down"
        }
    }
}

func historyDuration(_ duration: Double) -> String {
    let minutes = Int(duration / 60)
    if minutes >= 60, minutes % 60 == 0 { return L("history.hours", minutes / 60) }
    if minutes >= 60 { return L("uptime.hoursMinutes", minutes / 60, minutes % 60) }
    if minutes > 0 { return L("uptime.minutes", minutes) }
    return L("history.seconds", Int(duration))
}

private func clock(_ date: Date) -> String {
    let time = Calendar.current.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", time.hour ?? 0, time.minute ?? 0)
}

/// 摘要与趋势保持所选日期范围；只有明确点击时段，应用表才切换到该小时。
struct HistoryView: View {
    static let size = CGSize(width: 942, height: 704)
    let store: HistoryStore
    let eventUpdates: EventUpdates
    @State private var selection: HistorySelection
    @State private var parent: HistorySelection?
    @State private var metric: HistoryMetric = .cpu
    @State private var report: HistoryReport?
    @State private var focus: HistoryReport.Slot?
    @State private var hourApps: [AppUsage]?
    @State private var calendarOpen = false
    @State private var showEvents: Bool
    @State private var showResetAlert = false
    @State private var resetNote = ""
    @State private var updatedAt = Date()

    init(store: HistoryStore, eventUpdates: EventUpdates, initialSelection: HistorySelection = .today, showEvents: Bool = false) {
        _showEvents = State(initialValue: showEvents)
        self.store = store
        self.eventUpdates = eventUpdates
        _selection = State(initialValue: initialSelection)
    }

    private struct Request: Equatable {
        let selection: HistorySelection
        let revision: Int
    }

    var body: some View {
        let _ = Localization.shared.resolved
        let request = Request(selection: selection, revision: eventUpdates.reportRevision)
        WindowShell(title: L("history.title")) {
            railHeading(L("history.rangeLabel"))
            rangeButton(.today, "sun.max", "history.today")
            rangeButton(.last7Days, "calendar", "history.last7")
            rangeButton(.thisMonth, "calendar.badge.clock", "history.thisMonth")
            if selection.isCustom { rangeButton(selection, "calendar.circle", "history.customDay") }
            Divider().padding(.vertical, 11).padding(.horizontal, 10)
            railHeading(L("history.detailsLabel"))
            WindowNavItem(icon: "list.number", label: L("history.appRanking"), selected: !showEvents) { showEvents = false }
            WindowNavItem(icon: "waveform.path.ecg", label: L("history.eventsLabel"), selected: showEvents) { showEvents = true }
        } content: {
            VStack(spacing: 0) {
                header.padding(.horizontal, 24).frame(height: 66).padding(.top, 12)
                Divider()
                GeometryReader { available in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if let report {
                                overview(report)
                                HistoryTrend(slots: report.slots, events: report.events, metric: metric, singleDay: selection.singleDay,
                                             selected: focus?.id, onSelect: selectSlot)
                                    .id(selection)
                                details(report)
                                    .padding(15).frame(height: max(205, available.size.height - 426), alignment: .topLeading)
                                    .background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
                            } else {
                                ProgressView().frame(maxWidth: .infinity, minHeight: 340)
                            }
                            footer
                        }.padding(.horizontal, 22).padding(.vertical, 16)
                    }
                }
            }
        }
        .task(id: request) {
            let now = Date()
            let data = await Task.detached(priority: .userInitiated) { [store] in
                HistoryReport.load(store: store, selection: request.selection, now: now)
            }.value
            guard !Task.isCancelled else { return }
            report = data
            updatedAt = now
        }
        .onChange(of: eventUpdates.reportRevision) {
            focus = nil
            hourApps = nil
        }
        .onChange(of: eventUpdates.revision) {
            guard let range = report?.range else { return }
            report?.events = store.events(in: range)
        }
        .task(id: focus?.id) {
            guard let interval = focus?.interval else { return }
            let apps = await Task.detached(priority: .userInitiated) { [store] in
                store.summary(from: interval.start, to: interval.end).apps
            }.value
            guard !Task.isCancelled else { return }
            hourApps = apps
        }
    }

    private func railHeading(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).font(.system(size: 11, weight: .medium))
            .padding(.leading, 12).padding(.bottom, 4)
    }

    private func rangeButton(_ range: HistorySelection, _ icon: String, _ key: String) -> some View {
        WindowNavItem(icon: icon, label: L(key), selected: selection == range) {
            if selection != range { changeRange(range) }
        }
    }

    private func changeRange(_ next: HistorySelection, from: HistorySelection? = nil) {
        parent = from
        focus = nil
        hourApps = nil
        if next != selection { report = nil; selection = next }
    }

    private func selectSlot(_ slot: HistoryReport.Slot) {
        guard !slot.isEmpty else { return }
        if selection.singleDay {
            hourApps = nil
            focus = focus?.id == slot.id ? nil : slot
        } else {
            changeRange(.day(slot.id), from: selection)
        }
    }

    private var header: some View {
        let range = selection.range(now: updatedAt)
        return HStack(spacing: 10) {
            if let parent {
                Button { changeRange(parent) } label: { Image(systemName: "chevron.left") }
                    .help(L("history.back"))
            }
            Button {
                calendarOpen = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "calendar").foregroundStyle(.secondary)
                    Text(selection.singleDay ? HistoryCalendar.dayTitle(range.start) :
                            HistoryCalendar.dayTitle(range.start) + " – " + HistoryCalendar.dayTitle(range.end.addingTimeInterval(-1)))
                        .font(.system(size: 20, weight: .semibold))
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .help(L("history.chooseDay"))
            .popover(isPresented: $calendarOpen, arrowEdge: .bottom) {
                HistoryCalendarPicker(store: store, date: selection.singleDay ? range.start : updatedAt,
                                      metric: metric) { day in
                    calendarOpen = false
                    changeRange(.day(day), from: selection.singleDay ? parent : selection)
                }
            }
            Spacer()
        }
    }

    private func overview(_ data: HistoryReport) -> some View {
        let summary = data.summary
        let hasData = summary.trackDuration > 0
        let count = data.comparison.current.count
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                ForEach(HistoryMetric.allCases) { item in
                    Button { metric = item } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 6) {
                                Image(systemName: item.icon).foregroundStyle(item.color)
                                Text(item.title).fontWeight(.medium)
                                Spacer()
                                if count > 0 {
                                    Text(changeText(item, comparison: data.comparison))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }.font(.system(size: 12))
                            Text(hasData ? item.format(item.value(of: summary)) : "—")
                                .font(.system(size: 25, weight: .semibold, design: .rounded)).monospacedDigit()
                            Text(hasData ? detail(item, summary) : L("history.noRecord"))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .lineLimit(1).minimumScaleFactor(0.8).padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(item == metric ? Color.accentColor : Color.clear, lineWidth: 2))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(item == metric ? .isSelected : [])
                }
            }
            HStack {
                Text(L("history.recorded", historyDuration(summary.trackDuration)))
                Spacer()
                Text(count == 0 ? L("history.noComparison") : L("history.compare", selection.comparisonLabel, count))
            }.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
        }
    }

    private func detail(_ item: HistoryMetric, _ summary: UsageSummary) -> String {
        switch item {
        case .cpu: return L("history.cpuTotal") + "  " + HistoryMetric.cpuTime(summary.cpuSeconds)
        case .memory: return L("history.ofMemory", Fmt.percent(summary.memoryBytesAverage / Double(max(1, ProcessInfo.processInfo.physicalMemory))))
        case .network: return "↓ \(Fmt.bytes(summary.networkIn))     ↑ \(Fmt.bytes(summary.networkOut))"
        }
    }

    private func changeText(_ item: HistoryMetric, comparison: HistoryReport.Comparison) -> String {
        let delta = item.aggregate(comparison.current) - item.aggregate(comparison.previous)
        if abs(delta) < (item == .cpu ? 0.0005 : 1) { return L("history.unchanged") }
        if item == .cpu { return L("history.points", delta * 100) }
        return (delta > 0 ? "+" : delta < 0 ? "−" : "") + Fmt.bytes(abs(delta))
    }

    private func details(_ data: HistoryReport) -> some View {
        let events = focus.map { slot in data.events.filter { $0.overlaps(slot.interval) } } ?? data.events
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Text(showEvents ? L("event.count", events.count) : L("history.appRanking"))
                    .font(.system(size: 15, weight: .semibold))
                if let focus {
                    Text(clock(focus.id) + " – " + clock(focus.interval.end)).foregroundStyle(metric.color).monospacedDigit()
                    Spacer()
                    Button(L("history.allDay")) { self.focus = nil; hourApps = nil }
                        .controlSize(.small)
                } else {
                    if !showEvents { Text(L("history.byMetric", metric.appTitle)).foregroundStyle(.secondary) }
                    Spacer()
                }
                if showEvents {
                    Image(systemName: "info.circle").foregroundStyle(.secondary).help(L("event.rules"))
                }
            }.frame(height: 23)
            if showEvents { LoadEventList(events: events) }
            else { applicationSection(data) }
        }.frame(maxHeight: .infinity, alignment: .top)
    }

    private func applicationSection(_ data: HistoryReport) -> some View {
        let apps = focus == nil ? data.summary.apps : hourApps ?? []
        let ranked = apps.filter { metric.value(of: $0) > 0 }.sorted {
            let lhs = metric.value(of: $0), rhs = metric.value(of: $1)
            return lhs == rhs ? $0.name < $1.name : lhs > rhs
        }
        let maximum = ranked.first.map { metric.value(of: $0) } ?? 1
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Text(L("history.process")).frame(maxWidth: .infinity, alignment: .leading)
                ForEach(HistoryMetric.allCases) { item in
                    Button { metric = item } label: {
                        HStack(spacing: 3) {
                            if item == metric { Image(systemName: "arrow.down").font(.system(size: 9)) }
                            Text(item.appTitle)
                        }.frame(width: 116, alignment: .trailing).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(item == metric ? item.color : Color.secondary)
                }
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.horizontal, 10)
            Divider()
            if focus != nil && hourApps == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if ranked.isEmpty {
                Text(emptyApps(data, apps: apps)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(ranked.enumerated()), id: \.element.id) { i, app in
                            HStack(spacing: 12) {
                                HStack(spacing: 8) {
                                    Text("\(i + 1)").font(.caption).foregroundStyle(.secondary).frame(width: 18)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(app.name).lineLimit(1).truncationMode(.middle)
                                        GeometryReader { geo in
                                            Capsule().fill(metric.color.opacity(0.85))
                                                .frame(width: geo.size.width * CGFloat(metric.value(of: app) / maximum))
                                        }.frame(height: 3).background(Color.primary.opacity(0.07), in: Capsule())
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                ForEach(HistoryMetric.allCases) { item in
                                    let value = item.value(of: app)
                                    Text(item == .cpu ? HistoryMetric.cpuTime(value) : Fmt.bytes(value))
                                        .foregroundStyle(item == metric ? Color.primary : Color.secondary)
                                        .frame(width: 116, alignment: .trailing)
                                }
                            }.font(.system(size: 12)).monospacedDigit().padding(.horizontal, 10).frame(height: 37)
                            .help("\(app.name)   ↓ \(Fmt.bytes(app.networkIn))   ↑ \(Fmt.bytes(app.networkOut))")
                        }
                    }
                }.id(focus?.id).id(metric)
            }
        }.frame(maxHeight: .infinity, alignment: .top)
    }

    private func emptyApps(_ data: HistoryReport, apps: [AppUsage]) -> String {
        if data.range.end < updatedAt.addingTimeInterval(-Double(HistoryStore.appDayRetentionDays) * 86400) {
            return L("history.dayExpired", HistoryStore.appDayRetentionDays)
        }
        if let focus, focus.id < updatedAt.addingTimeInterval(-Double(HistoryStore.appHourRetentionDays) * 86400) {
            return L("history.hourExpired", HistoryStore.appHourRetentionDays)
        }
        return apps.isEmpty ? L("history.noAppRecords") : L("history.noMetricRecords", metric.appTitle)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(L("history.updated", clock(updatedAt)))
            Text("·")
            Text(L("history.localStorage", Fmt.bytes(report?.storageBytes ?? 0)))
            Spacer()
            if !resetNote.isEmpty { Text(resetNote).lineLimit(1) }
            Button(L("history.clear")) { showResetAlert = true }.buttonStyle(.plain)
                .alert(L("history.clearTitle"), isPresented: $showResetAlert) {
                    Button(L("history.clearConfirm"), role: .destructive) {
                        do {
                            try store.resetAll()
                            report = nil; eventUpdates.reportRevision &+= 1
                            resetNote = L("history.cleared")
                        } catch { resetNote = L("history.clearFailed", error.localizedDescription) }
                    }
                    Button(L("history.cancel"), role: .cancel) {}
                } message: { Text(L("history.clearMessage")) }
        }.font(.system(size: 11)).foregroundStyle(.secondary)
    }
}

private extension HistorySelection {
    var isCustom: Bool { if case .day = self { true } else { false } }
}
