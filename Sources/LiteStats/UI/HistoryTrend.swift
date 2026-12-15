import LiteStatsCore
import SwiftUI

/// 悬浮只更新这个子视图。查询存储与应用排序只发生在显式选择后。
struct HistoryTrend: View {
    let slots: [HistoryReport.Slot]
    let events: [LoadEvent]
    let metric: HistoryMetric
    let singleDay: Bool
    let selected: Date?
    let onSelect: (HistoryReport.Slot) -> Void
    @State private var hovered: Date?

    private func label(_ slot: HistoryReport.Slot, full: Bool = false) -> String {
        let calendar = Calendar.current
        let date = slot.interval.start
        let hour = calendar.component(.hour, from: date)
        let short = singleDay ? String(format: "%02d", hour) : "\(calendar.component(.day, from: date))"
        if !full { return short }
        let title = HistoryChartData.tooltipTitle(label: short, date: date, isSingleDay: singleDay,
                                                 language: LanguageStore.shared.current)
        guard singleDay else { return title }
        if slots.count > 24 { return title + " " + (calendar.timeZone.abbreviation(for: date) ?? "") }
        return title + String(format: "–%02d:00", calendar.component(.hour, from: slot.interval.end))
    }

    var body: some View {
        let values = slots.map { metric.aggregate($0.hours) }
        let peak = slots.indices.filter { !slots[$0].isEmpty }.max { values[$0] < values[$1] }
        let maxValue = peak.map { values[$0] } ?? 0
        let limit = metric == .cpu ? min(1, max(0.1, ceil(maxValue * 10) / 10)) : max(1, maxValue)
        let active = hovered ?? selected
        let index = slots.firstIndex { $0.id == active } ?? peak
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text((singleDay ? L("history.hourly") : L("history.daily")) + " · " + metric.title)
                    .font(.system(size: 14, weight: .semibold))
                if !events.isEmpty {
                    Circle().fill(.orange).frame(width: 6, height: 6)
                    Text(L("event.marker")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let index {
                    let slot = slots[index]
                    Text((active == nil ? L("history.highest") + "  " : "") + label(slot, full: true) + "   " +
                         (slot.isEmpty ? L("history.noRecord") : metric.format(values[index])))
                        .monospacedDigit().font(.system(size: 12, weight: .medium))
                }
            }
            if peak == nil {
                Text(L("history.noRecords")).foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 126)
            } else {
                HStack(spacing: 10) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(metric.format(limit))
                        Spacer()
                        Text(metric.format(limit / 2))
                        Spacer()
                        Text("0")
                    }.font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(height: 116).padding(.bottom, 10)
                    ZStack(alignment: .top) {
                        VStack(spacing: 0) {
                            Divider(); Spacer(); Divider(); Spacer(); Divider()
                        }.frame(height: 104).padding(.top, 6)
                        HStack(alignment: .bottom, spacing: 0) {
                            ForEach(slots.indices, id: \.self) { i in
                                let slot = slots[i]
                                let isActive = active == slot.id
                                let high = i == peak && maxValue > 0
                                let showLabel = slots.count <= 10 || i % (singleDay ? 3 : 4) == 0 || i == slots.count - 1
                                Button { onSelect(slot) } label: {
                                    VStack(spacing: 3) {
                                        GeometryReader { geo in
                                            let width = min(44, geo.size.width * 0.64)
                                            let height = max(3, 104 * values[i] / limit)
                                            ZStack(alignment: .bottom) {
                                                if isActive {
                                                    RoundedRectangle(cornerRadius: 5).fill(metric.color.opacity(0.13))
                                                }
                                                if slot.isEmpty {
                                                    Capsule().fill(Color.secondary.opacity(0.35)).frame(width: min(8, width), height: 2)
                                                } else {
                                                    RoundedRectangle(cornerRadius: min(4, CGFloat(height) / 2))
                                                        .fill(metric.color.opacity(isActive || high ? 1 : (selected == nil ? 0.66 : 0.33)))
                                                        .frame(width: width, height: CGFloat(height))
                                                }
                                            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                        }.frame(height: 110)
                                        .overlay(alignment: .top) {
                                            if events.contains(where: { $0.overlaps(slot.interval) }) {
                                                Circle().fill(.orange).frame(width: 6, height: 6).offset(y: -3)
                                            }
                                        }
                                        Text(showLabel ? label(slot) : " ")
                                            .font(.system(size: 10, weight: isActive ? .bold : .regular))
                                            .foregroundStyle(isActive ? Color.primary : .secondary).frame(height: 13)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                .accessibilityLabel(label(slot, full: true) + " " + (slot.isEmpty ? L("history.noRecord") : metric.format(values[i])))
                                .onHover { inside in
                                    if inside { hovered = slot.id } else if hovered == slot.id { hovered = nil }
                                }
                            }
                        }
                    }
                }.frame(height: 126)
            }
            HStack(spacing: 5) {
                if let index, !slots[index].isEmpty {
                    let slot = slots[index]
                    Text(L("history.recorded", historyDuration(slot.duration)))
                    Text("·")
                    ForEach(HistoryMetric.allCases) { item in
                        Text(item.title + " " + item.format(item.aggregate(slot.hours)))
                    }
                }
                Spacer()
                if peak != nil { Text(L(singleDay ? "history.clickHour" : "history.clickDay")) }
            }.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(15).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// 仅打开日历时查询当前月份，不在常驻监控时计算热力图。
struct HistoryCalendarPicker: View {
    let store: HistoryStore
    let date: Date
    let metric: HistoryMetric
    let choose: (Date) -> Void
    @State private var month: Date
    @State private var heat: [Date: Double] = [:]

    init(store: HistoryStore, date: Date, metric: HistoryMetric, choose: @escaping (Date) -> Void) {
        self.store = store
        self.date = date
        self.metric = metric
        self.choose = choose
        _month = State(initialValue: HistoryCalendar.startOfMonth(for: date))
    }

    var body: some View {
        let peak = heat.values.max() ?? 0
        VStack(spacing: 10) {
            HStack {
                Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                Spacer()
                Text(HistoryCalendar.monthTitle(month)).fontWeight(.semibold)
                Spacer()
                Button { shift(1) } label: { Image(systemName: "chevron.right") }
                    .disabled(HistoryCalendar.isCurrentMonth(month))
            }.buttonStyle(.plain)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
                ForEach(HistoryCalendar.weekdaySymbols, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                ForEach(Array(HistoryCalendar.weeks(in: month).flatMap { $0 }.enumerated()), id: \.offset) { _, day in
                    if let day {
                        let value = heat[day]
                        let ratio = peak > 0 ? (value ?? 0) / peak : 0
                        Button { choose(day) } label: {
                            Text("\(Calendar.current.component(.day, from: day))")
                                .frame(maxWidth: .infinity).frame(height: 28)
                                .background(metric.color.opacity(value == nil ? 0 : 0.1 + 0.52 * ratio), in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Calendar.current.isDate(day, inSameDayAs: date) ? metric.color : .clear))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(day > Date()).help(value.map { metric.format($0) } ?? L("history.noRecord"))
                    } else { Color.clear.frame(height: 28) }
                }
            }
            Text(L("history.heatLegend", metric.title)).font(.caption).foregroundStyle(.secondary)
        }.padding(16).frame(width: 310)
        .task(id: month) {
            let start = month
            guard let end = Calendar.current.date(byAdding: .month, value: 1, to: start) else { return }
            let days = await Task.detached(priority: .userInitiated) { [store, metric] in
                HistoryChartData.dailyTotals(hourly: store.summary(from: start, to: end).hourly, metric: metric)
            }.value
            guard !Task.isCancelled else { return }
            heat = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0.total) })
        }
    }

    private func shift(_ amount: Int) {
        heat = [:]
        month = Calendar.current.date(byAdding: .month, value: amount, to: month) ?? month
    }
}
