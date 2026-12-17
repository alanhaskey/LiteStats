import LiteStatsCore
import SwiftUI

/// 悬浮只更新这个子视图。查询存储与应用排序只发生在显式选择后。
struct HistoryTrend: View {
    // macOS 常显滚动条会占据内容高度，给日期轴单独留出空间。
    static let scrollbarSpace: CGFloat = 20
    let slots: [HistoryReport.Slot]
    let events: [LoadEvent]
    let metric: HistoryMetric
    let singleDay: Bool
    let archived: Bool
    let selected: Date?
    let onSelect: (HistoryReport.Slot) -> Void
    @State private var hovered: Date?

    private func label(_ slot: HistoryReport.Slot, full: Bool = false) -> String {
        let calendar = Calendar.current
        let date = slot.interval.start
        if !singleDay {
            if full { return HistoryCalendar.dayTitle(date) }
            return "\(calendar.component(.month, from: date))/\(calendar.component(.day, from: date))"
        }
        let short = String(format: "%02d", calendar.component(.hour, from: date))
        if !full { return short }
        let title = HistoryChartData.tooltipTitle(label: short, date: date, isSingleDay: true)
        if slots.count > 24 { return title + " " + (calendar.timeZone.abbreviation(for: date) ?? "") }
        return title + String(format: "–%02d:00", calendar.component(.hour, from: slot.interval.end))
    }

    var body: some View {
        let longRange = slots.count > 31
        let values = slots.map { $0.bucket.map(metric.value(of:)) }
        let peak = values.indices.compactMap { i in values[i].map { (index: i, value: $0) } }.max { $0.value < $1.value }
        let maxValue = peak?.value ?? 0
        let limit = metric == .cpu ? min(1, max(0.1, ceil(maxValue * 10) / 10)) : max(1, maxValue)
        let active = hovered ?? selected
        let index = slots.firstIndex { $0.id == active } ?? peak?.index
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
                         (values[index].map(metric.format) ?? L("history.noRecord")))
                        .monospacedDigit().font(.system(size: 12, weight: .medium))
                }
            }
            if peak == nil {
                Text(archived ? historyText("仅保留当日汇总，小时明细已过期。", "Only the daily summary remains. Hourly details have expired.")
                              : L("history.noRecords"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 126)
            } else {
                HStack(alignment: .top, spacing: 10) {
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
                        GeometryReader { geo in
                            let fit = geo.size.width / CGFloat(slots.count)
                            let width = longRange ? max(20, fit) : fit
                            ScrollView(.horizontal, showsIndicators: longRange) {
                                LazyHStack(spacing: 0) {
                                    ForEach(slots.indices, id: \.self) { i in
                                        bar(at: i, value: values[i], limit: limit, width: width,
                                            high: i == peak?.index && maxValue > 0, active: active == slots[i].id)
                                    }
                                }.frame(height: 126)
                            }.defaultScrollAnchor(.trailing)
                        }
                    }
                }.frame(height: 126 + (longRange ? Self.scrollbarSpace : 0))
            }
            HStack(spacing: 5) {
                if let index, let bucket = slots[index].bucket {
                    Text(L("history.recorded", historyDuration(bucket.coveredSeconds)))
                    Text("·")
                    ForEach(HistoryMetric.allCases) { item in
                        Text(item.title + " " + item.format(item.value(of: bucket)))
                    }
                }
                Spacer()
                if archived && peak != nil {
                    Text(historyText("部分小时明细已过期", "Some hourly details have expired"))
                } else if peak != nil { Text(L(singleDay ? "history.clickHour" : "history.clickDay")) }
            }.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(15).background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
    }

    private func bar(at index: Int, value: Double?, limit: Double, width: CGFloat, high: Bool, active: Bool) -> some View {
        let slot = slots[index]
        let barWidth = min(44, width * 0.64)
        let stride = singleDay ? 3 : max(1, Int(ceil(60 / width)))
        let showLabel = singleDay ? index % stride == 0
            : index % stride == stride / 2 && index + stride / 2 < slots.count
        return Button { onSelect(slot) } label: {
            VStack(spacing: 3) {
                ZStack(alignment: .bottom) {
                    if active { RoundedRectangle(cornerRadius: 5).fill(metric.color.opacity(0.13)) }
                    if let value {
                        let height = max(3, 104 * value / limit)
                        RoundedRectangle(cornerRadius: min(4, height / 2))
                            .fill(metric.color.opacity(active || high ? 1 : (selected == nil ? 0.66 : 0.33)))
                            .frame(width: barWidth, height: height)
                    } else {
                        Capsule().fill(Color.secondary.opacity(0.35)).frame(width: min(8, barWidth), height: 2)
                    }
                }.frame(width: width, height: 110, alignment: .bottom)
                .overlay(alignment: .top) {
                    if events.contains(where: { $0.overlaps(slot.interval) }) {
                        Circle().fill(.orange).frame(width: 6, height: 6)
                    }
                }
                Text(showLabel ? label(slot) : " ")
                    .font(.system(size: 10, weight: active ? .bold : .regular))
                    .foregroundStyle(active ? Color.primary : .secondary).fixedSize().frame(width: width, height: 13)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityLabel(label(slot, full: true) + " " + (value.map(metric.format) ?? L("history.noRecord")))
        .onHover { inside in
            if inside { hovered = slot.id } else if hovered == slot.id { hovered = nil }
        }
    }
}
