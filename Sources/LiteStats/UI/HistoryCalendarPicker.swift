import LiteStatsCore
import SwiftUI

/// 一次点击可直接应用为单日；第二次点击确定另一端。翻月、翻年不改变草稿。
struct HistoryCalendarPicker: View {
    let store: HistoryStore
    let metric: HistoryMetric?
    let choose: (HistorySelection) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var month: Date
    @State private var first: Date
    @State private var last: Date
    @State private var pickingEnd = false
    @State private var heat: [Date: Double] = [:]

    init(store: HistoryStore, range: DateInterval, metric: HistoryMetric?, choose: @escaping (HistorySelection) -> Void) {
        self.store = store
        self.metric = metric
        self.choose = choose
        let end = HistoryCalendar.calendar.startOfDay(for: range.end.addingTimeInterval(-1))
        _first = State(initialValue: range.start)
        _last = State(initialValue: end)
        _month = State(initialValue: HistoryCalendar.startOfMonth(for: end))
    }

    var body: some View {
        let peak = heat.values.max() ?? 0
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                step(-12, "chevron.left.2", historyText("上一年", "Previous year"))
                step(-1, "chevron.left", historyText("上个月", "Previous month"))
                Spacer()
                Text(HistoryCalendar.monthTitle(month)).fontWeight(.semibold)
                Spacer()
                step(1, "chevron.right", historyText("下个月", "Next month"))
                step(12, "chevron.right.2", historyText("下一年", "Next year"))
            }.buttonStyle(.plain)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
                ForEach(HistoryCalendar.weekdaySymbols, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                ForEach(Array(HistoryCalendar.weeks(in: month).joined().enumerated()), id: \.offset) { _, day in
                    if let day { cell(day, peak: peak) }
                    else { Color.clear.frame(height: 30) }
                }
            }
            Divider()
            HStack {
                DatePicker(historyText("开始日期", "Start date"), selection: endpoint(start: true),
                           in: ...Date(), displayedComponents: .date).labelsHidden().datePickerStyle(.field)
                Text("–").foregroundStyle(.secondary)
                DatePicker(historyText("结束日期", "End date"), selection: endpoint(start: false),
                           in: ...Date(), displayedComponents: .date).labelsHidden().datePickerStyle(.field)
                Spacer()
                Button(L("history.today")) {
                    select(HistoryCalendar.calendar.startOfDay(for: Date()))
                    month = HistoryCalendar.startOfMonth(for: Date())
                }.foregroundStyle(Color.accentColor)
            }.buttonStyle(.plain).fontWeight(.medium)
            Text(pickingEnd ? historyText("再选一天确定范围，或直接应用单日。", "Pick another date or apply this single day.")
                            : historyText("选一天查看单日，选两天查看区间。", "Select one day or two dates for a range."))
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                let count = (HistoryCalendar.calendar.dateComponents([.day], from: first, to: last).day ?? 0) + 1
                Text(historyText("共 \(count) 天", count == 1 ? "1 day" : "\(count) days")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("history.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(historyText("应用", "Apply")) {
                    choose(first == last ? .day(first) : .custom(start: first, end: last))
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 380)
        .task(id: month) {
            heat = [:]
            let start = month
            guard let metric, let end = HistoryCalendar.calendar.dateInterval(of: .month, for: start)?.end else { return }
            let days = await Task.detached(priority: .userInitiated) { [store] in
                store.summary(from: start, to: end).daily
            }.value
            guard !Task.isCancelled else { return }
            heat = Dictionary(uniqueKeysWithValues: days.map { ($0.start, metric.value(of: $0)) })
        }
    }

    private func endpoint(start: Bool) -> Binding<Date> {
        Binding(get: { start ? first : last }, set: { value in
            let day = HistoryCalendar.calendar.startOfDay(for: value)
            if start { first = day; last = max(day, last) }
            else { last = day; first = min(first, day) }
            pickingEnd = false
            month = HistoryCalendar.startOfMonth(for: day)
        })
    }

    private func step(_ amount: Int, _ icon: String, _ help: String) -> some View {
        let next = HistoryCalendar.calendar.date(byAdding: .month, value: amount, to: month) ?? month
        return Button { month = next } label: { Image(systemName: icon).frame(width: 18, height: 20) }
            .disabled(next > Date()).help(help).accessibilityLabel(help)
    }

    private func select(_ date: Date) {
        if pickingEnd {
            last = max(first, date)
            first = min(first, date)
        } else {
            first = date
            last = date
        }
        pickingEnd.toggle()
    }

    private func cell(_ day: Date, peak: Double) -> some View {
        let endpoint = day == first || day == last
        let inRange = (first...last).contains(day)
        let value = heat[day]
        return Button { select(day) } label: {
            Text("\(HistoryCalendar.calendar.component(.day, from: day))")
                .fontWeight(endpoint ? .bold : .regular)
                .frame(maxWidth: .infinity).frame(height: 30)
                .background(Color.accentColor.opacity(endpoint ? 0.28 : inRange ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(endpoint ? Color.accentColor : .clear))
                .overlay(alignment: .bottom) {
                    if let value, let metric {
                        Capsule().fill(metric.color.opacity(0.35 + (peak > 0 ? 0.65 * value / peak : 0)))
                            .frame(width: 20, height: 3).padding(.bottom, 2)
                    }
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(day > Date())
            .accessibilityAddTraits(inRange ? .isSelected : [])
            .help(metric.map { item in value.map(item.format) ?? L("history.noRecord") } ?? HistoryCalendar.dayTitle(day))
    }
}
