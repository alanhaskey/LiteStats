import Foundation
import LiteStatsCore

/// 图表的纯计算部分（可单测）
enum HistoryChartData {
    struct DayTotal: Equatable {
        let date: Date      // 当天 00:00
        let total: Double
    }

    /// 日历和趋势图统一口径：整机平均 CPU、按时间加权的平均内存、累计网络流量。
    static func dailyTotals(hourly: [HourlyBucket], metric: HistoryMetric,
                            calendar: Calendar = .current) -> [DayTotal] {
        let days = Dictionary(grouping: hourly) { calendar.startOfDay(for: $0.hourStart) }
        return days.map { DayTotal(date: $0.key, total: metric.aggregate($0.value)) }
            .sorted { $0.date < $1.date }
    }

    /// 悬浮气泡与峰值行的标题。
    /// - 单日（今天 / 某一天）：小时桶 → "17:00"
    /// - 多日（近 7 天 / 本月）：天桶 → "10 月 10 日"（早期版本一律加 ":00"，把 10 号显示成了 10:00）
    static func tooltipTitle(label: String, date: Date, isSingleDay: Bool,
                             language: AppLanguage.Resolved = .chinese,
                             calendar: Calendar = .current) -> String {
        guard !isSingleDay else { return "\(label):00" }
        // 日期跟随语言：中文"10 月 10 日"、英文"Oct 10"
        let formatter = DateFormatter()
        formatter.locale = language.locale
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }
}

enum HistorySelection: Hashable, Sendable {
    case today
    case last7Days
    case thisMonth
    case day(Date)
}

/// 日历的纯计算部分（周一起始的 6×7 月网格）
enum HistoryCalendar {
    /// 周一为一周起点。用只读常量而不是 var：Swift 6 下可变全局状态不可并发安全。
    static let calendar: Calendar = {
        var c = Calendar.current
        c.firstWeekday = 2      // 周一
        return c
    }()

    /// 表头：中文「一…日」，英文区域化的 Mon…Sun
    @MainActor static var weekdaySymbols: [String] { Localization.shared.weekdaySymbols }

    static func startOfMonth(for date: Date) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
    }

    static func isCurrentMonth(_ month: Date) -> Bool {
        calendar.isDate(month, equalTo: Date(), toGranularity: .month)
    }

    @MainActor static func monthTitle(_ month: Date) -> String {
        Localization.shared.monthTitle(month)
    }

    @MainActor static func dayTitle(_ date: Date) -> String {
        Localization.shared.dayTitle(date)
    }

    /// 返回 6 周 × 7 天，不属于本月的格子为 nil
    static func weeks(in month: Date) -> [[Date?]] {
        let start = startOfMonth(for: month)
        guard let range = calendar.range(of: .day, in: .month, for: start) else { return [] }
        let firstWeekday = calendar.component(.weekday, from: start)
        // weekday: 周日=1 … 周六=7；网格从周一开始
        let leading = (firstWeekday - calendar.firstWeekday + 7) % 7

        var slots: [Date?] = Array(repeating: nil, count: leading)
        for day in range {
            if let date = calendar.date(byAdding: .day, value: day - 1, to: start) {
                slots.append(date)
            }
        }
        while slots.count % 7 != 0 { slots.append(nil) }
        while slots.count < 42 { slots.append(nil) }

        return stride(from: 0, to: 42, by: 7).map { Array(slots[$0..<($0 + 7)]) }
    }
}

extension HistorySelection {
    var singleDay: Bool {
        switch self {
        case .today, .day: true
        case .last7Days, .thisMonth: false
        }
    }

    var comparisonLabel: String {
        switch self {
        case .today, .day: L("history.previousDay")
        case .last7Days: L("history.previousWeek")
        case .thisMonth: L("history.previousMonth")
        }
    }

    /// 单日图保留尚未采样的时段；按自然日走日历，夏令时有 23 或 25 格。
    func range(now: Date, calendar: Calendar = .current) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        switch self {
        case .today: return DateInterval(start: today, end: tomorrow)
        case .day(let date): return calendar.dateInterval(of: .day, for: date) ?? DateInterval(start: date, duration: 86400)
        case .last7Days: return DateInterval(start: calendar.date(byAdding: .day, value: -6, to: today) ?? today, end: tomorrow)
        case .thisMonth: return DateInterval(start: calendar.dateInterval(of: .month, for: today)?.start ?? today, end: tomorrow)
        }
    }
}

/// 只在历史窗口打开或切换范围时生成，不在采集热路径上保存第二份明细。
struct HistoryReport: Sendable {
    struct Slot: Identifiable, Sendable {
        let interval: DateInterval
        let hours: [HourlyBucket]
        var id: Date { interval.start }
        var duration: Double { hours.reduce(0) { $0 + ($1.coveredSeconds ?? 3600) } }
        var isEmpty: Bool { hours.isEmpty || duration <= 0 }
    }

    let range: DateInterval
    let summary: UsageSummary
    let slots: [Slot]
    let comparison: Comparison
    let storageBytes: UInt64
    var events: [LoadEvent]

    struct Comparison: Sendable {
        var current: [HourlyBucket] = []
        var previous: [HourlyBucket] = []
    }

    static func slots(hours: [HourlyBucket], range: DateInterval, singleDay: Bool,
                      calendar: Calendar = .current) -> [Slot] {
        let groups = Dictionary(grouping: hours) { singleDay ? $0.hourStart : calendar.startOfDay(for: $0.hourStart) }
        var result: [Slot] = []
        var start = range.start
        while start < range.end {
            guard let end = calendar.date(byAdding: singleDay ? .hour : .day, value: 1, to: start), end > start else { break }
            result.append(Slot(interval: DateInterval(start: start, end: end), hours: groups[start] ?? []))
            start = end
        }
        return result
    }

    /// 同比只配对两边都有记录、且已经结束的本地小时。月末没有对应日时跳过，
    /// 不拿今天半小时的流量和昨天一整小时比，也不把停机时段当成零负载。
    static func compare(_ hours: [HourlyBucket], with previous: [HourlyBucket], selection: HistorySelection,
                        now: Date, calendar: Calendar = .current) -> Comparison {
        let byStart = Dictionary(grouping: previous, by: \.hourStart)
        var used = Set<Date>()
        var result = Comparison()
        for hour in hours where hour.hourStart.addingTimeInterval(3600) <= now {
            let date = hour.hourStart
            guard let prior = calendar.date(byAdding: selection == .thisMonth ? .month : .day,
                                            value: selection == .last7Days ? -7 : -1, to: date),
                  selection != .thisMonth || calendar.component(.day, from: date) == calendar.component(.day, from: prior),
                  calendar.component(.hour, from: date) == calendar.component(.hour, from: prior),
                  let match = byStart[prior]?.first, (match.coveredSeconds ?? 3600) > 0,
                  (hour.coveredSeconds ?? 3600) > 0, used.insert(prior).inserted else { continue }
            result.current.append(hour)
            result.previous.append(match)
        }
        return result
    }

    static func load(store: HistoryStore, selection: HistorySelection, now: Date = Date()) -> Self {
        let range = selection.range(now: now)
        let summary = store.summary(from: range.start, to: min(now, range.end))
        let priorStart = Calendar.current.date(byAdding: selection == .thisMonth ? .month : .day,
                                              value: selection == .last7Days ? -7 : -1, to: range.start) ?? range.start
        let previous = store.summary(from: priorStart, to: range.start)
        return Self(range: range, summary: summary,
                    slots: slots(hours: summary.hourly, range: range, singleDay: selection.singleDay),
                    comparison: compare(summary.hourly, with: previous.hourly, selection: selection, now: now),
                    storageBytes: store.storageBytes, events: store.events(in: range))
    }
}

enum HistoryMetric: String, CaseIterable, Identifiable, Sendable {
    case cpu, memory, network
    var id: String { rawValue }
    static let cores = max(1, ProcessInfo.processInfo.processorCount)

    var title: String {
        switch self {
        case .cpu: L("history.cpuAverage")
        case .network: L("history.traffic")
        case .memory: L("history.memoryAverage")
        }
    }

    var appTitle: String {
        switch self {
        case .cpu: L("history.cpuTime")
        case .memory: L("history.memoryPeak")
        case .network: L("history.networkTotal")
        }
    }

    func aggregate(_ hours: [HourlyBucket], cores: Int = Self.cores) -> Double {
        if self == .network { return hours.reduce(0) { $0 + Double($1.networkTotal) } }
        var integral = 0.0, duration = 0.0
        for hour in hours {
            let dt = hour.coveredSeconds ?? 3600
            guard dt > 0 else { continue }
            integral += self == .cpu ? hour.cpuSeconds : hour.memoryBytesAverage * dt
            duration += dt
        }
        guard duration > 0 else { return 0 }
        return self == .cpu ? min(1, integral / duration / Double(max(1, cores))) : integral / duration
    }

    func value(of summary: UsageSummary) -> Double {
        switch self {
        case .cpu: summary.averageCPUUsage(coreCount: Self.cores)
        case .memory: summary.memoryBytesAverage
        case .network: Double(summary.networkTotal)
        }
    }

    func value(of app: AppUsage) -> Double {
        switch self {
        case .cpu: app.cpuSeconds
        case .network: Double(app.networkTotal)
        case .memory: Double(app.peakMemoryBytes)
        }
    }

    func format(_ value: Double) -> String {
        self == .cpu ? Fmt.percent(value) : Fmt.bytes(value)
    }

    static func cpuTime(_ seconds: Double) -> String {
        if seconds >= 3600 { return L("history.coreHours", seconds / 3600) }
        if seconds >= 60 { return L("history.coreMinutes", seconds / 60) }
        return L("history.coreSeconds", seconds)
    }
}
