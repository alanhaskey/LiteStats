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
    private enum Page { case apps, events, ai }
    @State private var page: Page
    @State private var initialAIAccountID: UUID?
    @State private var aiGeneration = 0
    private var showEvents: Bool { page == .events }
    @State private var showResetAlert = false
    @State private var resetNote = ""
    @State private var updatedAt = Date()

    init(store: HistoryStore, eventUpdates: EventUpdates, initialSelection: HistorySelection = .today,
         showEvents: Bool = false, initialAIAccountID: UUID? = nil) {
        _page = State(initialValue: initialAIAccountID != nil ? .ai : (showEvents ? .events : .apps))
        _initialAIAccountID = State(initialValue: initialAIAccountID)
        self.store = store
        self.eventUpdates = eventUpdates
        _selection = State(initialValue: initialSelection)
    }

    private struct Request: Equatable {
        let selection: HistorySelection
        let revision: Int
        let isAI: Bool
    }

    var body: some View {
        let _ = Localization.shared.resolved
        let request = Request(selection: selection, revision: eventUpdates.reportRevision, isAI: page == .ai)
        WindowShell(title: L("history.title")) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    railHeading(L("history.rangeLabel"))
                    rangeButton(.today, "sun.max", L("history.today"))
                    rangeButton(.yesterday, "clock.arrow.circlepath", historyText("昨天", "Yesterday"))
                    rangeButton(.last7Days, "calendar", L("history.last7"))
                    rangeButton(.last30Days, "calendar.badge.clock", historyText("近 30 天", "Last 30 days"))
                    rangeButton(.thisMonth, "calendar.day.timeline.left", L("history.thisMonth"))
                    rangeButton(.thisYear, "calendar.circle", historyText("今年", "This year"))
                    WindowNavItem(icon: "calendar.badge.plus", label: historyText("自定义日期", "Custom dates"),
                                  selected: selection.isCustom) { calendarOpen = true }
                    Divider().padding(.vertical, 11).padding(.horizontal, 10)
                    railHeading(L("history.detailsLabel"))
                    WindowNavItem(icon: "list.number", label: L("history.appRanking"), selected: page == .apps) { page = .apps }
                    WindowNavItem(icon: "waveform.path.ecg", label: L("history.eventsLabel"), selected: showEvents) { page = .events }
                    WindowNavItem(icon: "sparkles", label: historyText("AI 用量", "AI usage"), selected: page == .ai) { page = .ai }
                }
            }
        } content: {
            VStack(spacing: 0) {
                header.padding(.horizontal, 24).frame(height: 66).padding(.top, 12)
                Divider()
                if page == .ai {
                    AIHistoryView(range: selection.range(now: updatedAt), initialAccountID: initialAIAccountID, selection: selection)
                        .id(aiGeneration)
                } else {
                    systemReport
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LiteStats.showAIHistory"))) { notification in
            guard let accountID = notification.object as? UUID else { return }
            calendarOpen = false
            initialAIAccountID = accountID
            updatedAt = Date()
            aiGeneration &+= 1
            page = .ai
        }
        .task(id: request) {
            let now = Date()
            guard !request.isAI else { updatedAt = now; return }
            let data = await Task.detached(priority: .userInitiated) { [store] in
                HistoryReport.load(store: store, selection: request.selection, now: now)
            }.value
            guard !Task.isCancelled else { return }
            report = data
            updatedAt = now
        }
        .onChange(of: AIMonitor.shared.revision) {
            if page == .ai && !Calendar.current.isDateInToday(updatedAt) { updatedAt = Date() }
        }
        .onChange(of: eventUpdates.reportRevision) {
            if page == .ai { AIMonitor.shared.refresh() }
            focus = nil
            hourApps = nil
        }
        .onChange(of: eventUpdates.revision) {
            guard page != .ai, let range = report?.range else { return }
            report?.events = store.events(in: range)
        }
        .task(id: page == .apps ? focus?.id : nil) {
            guard page == .apps, let interval = focus?.interval else { return }
            let apps = await Task.detached(priority: .userInitiated) { [store] in
                store.summary(from: interval.start, to: interval.end).apps
            }.value
            guard !Task.isCancelled else { return }
            hourApps = apps
        }
    }

    private var systemReport: some View {
        GeometryReader { available in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let report {
                        overview(report)
                        HistoryTrend(slots: report.slots, events: report.events, metric: metric, singleDay: report.singleDay,
                                     archived: report.singleDay && report.summary.hasArchivedDays,
                                     selected: focus?.id, onSelect: selectSlot)
                            .id(selection)
                        let extra = report.slots.count > 31 && report.summary.trackDuration > 0 ? HistoryTrend.scrollbarSpace : 0
                        details(report)
                            .padding(15).frame(height: max(205, available.size.height - 426) - extra, alignment: .topLeading)
                            .background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 340)
                    }
                    footer
                }.padding(.horizontal, 22).padding(.vertical, 16)
            }
        }
    }

    private func railHeading(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).font(.system(size: 11, weight: .medium))
            .padding(.leading, 12).padding(.bottom, 4)
    }

    private func rangeButton(_ range: HistorySelection, _ icon: String, _ label: String) -> some View {
        WindowNavItem(icon: icon, label: label, selected: selection == range) {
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
        if report?.singleDay == true {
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
                    Text(HistoryCalendar.rangeTitle(range))
                        .font(.system(size: 20, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .help(historyText("选择单日或起止日期", "Choose a day or date range"))
            .popover(isPresented: $calendarOpen, arrowEdge: .bottom) {
                HistoryCalendarPicker(store: store, range: range, metric: page == .ai ? nil : metric) { next in
                    calendarOpen = false
                    let isDay = Calendar.current.isDate(range.start, inSameDayAs: range.end.addingTimeInterval(-1))
                    if case .day = next {
                        changeRange(next, from: isDay ? parent : selection)
                    } else {
                        changeRange(next)
                    }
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
                                Text(item == .network ? historyText("网络流量", "Traffic") : item.title).fontWeight(.medium)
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
                Text(hasData ? L("history.recorded", historyDuration(summary.trackDuration)) : L("history.noRecords"))
                Spacer()
                Text(comparisonTitle(data))
            }.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
        }
    }

    private func comparisonTitle(_ data: HistoryReport) -> String {
        let count = data.comparison.current.count
        guard count > 0 else { return historyText("暂无可对比的时段", "No matching periods") }
        let prior = HistoryCalendar.rangeTitle(data.period.previous)
        if data.comparison.daily {
            return historyText("较 \(prior) · \(count) 天有共同记录", "vs. \(prior) · \(count) matched days")
        }
        return L("history.compare", prior, count)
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
        let days = HistoryStore.eventRetentionDays
        let cutoff = updatedAt.addingTimeInterval(-Double(days) * 86400)
        let interval = focus?.interval ?? data.range
        let expired = events.isEmpty && interval.end <= cutoff
        let eventTitle = events.isEmpty ? L("history.eventsLabel") : L("event.count", events.count)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Text(showEvents ? eventTitle : L("history.appRanking"))
                    .font(.system(size: 15, weight: .semibold))
                if let focus {
                    Text(clock(focus.id) + " – " + clock(focus.interval.end)).foregroundStyle(metric.color).monospacedDigit()
                    Spacer()
                    Button(L("history.allDay")) { self.focus = nil; hourApps = nil }
                        .controlSize(.small)
                } else {
                    if !showEvents {
                        Text(L("history.byMetric", metric.appTitle)).foregroundStyle(.secondary)
                        let days = HistoryStore.appDayRetentionDays
                        if !data.summary.apps.isEmpty && data.range.start < updatedAt.addingTimeInterval(-Double(days) * 86400) {
                            Text(historyText("仅保留近 \(days) 天", "Last \(days) days only")).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                if showEvents {
                    if !expired && interval.start < cutoff {
                        let limit = HistoryStore.eventLimit
                        Text(historyText("近 \(days) 天 · 最多 \(limit) 条", "Last \(days) days · up to \(limit) events"))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "info.circle").foregroundStyle(.secondary).help(L("event.rules"))
                }
            }.frame(height: 23)
            if !showEvents {
                applicationSection(data)
            } else if expired {
                Text(historyText("异常事件仅保留近 \(days) 天。", "Load events are kept for \(days) days."))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LoadEventList(events: events)
            }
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
            if let report { Text(L("history.localStorage", Fmt.bytes(report.storageBytes))) }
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
    var isCustom: Bool {
        switch self {
        case .day, .custom: true
        default: false
        }
    }
}
