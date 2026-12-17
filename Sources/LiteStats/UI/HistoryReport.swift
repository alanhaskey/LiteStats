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

@MainActor func historyText(_ zh: String, _ en: String) -> String {
    Localization.shared.resolved == .chinese ? zh : en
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
        Localization.shared.dateFormatter("yMMMd").string(from: date)
    }

    @MainActor static func rangeTitle(_ range: DateInterval) -> String {
        let last = range.end.addingTimeInterval(-1)
        if calendar.isDate(range.start, inSameDayAs: last) { return dayTitle(range.start) }
        return dayTitle(range.start) + " – " + dayTitle(last)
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

/// 只在历史窗口打开或切换范围时生成，不在采集热路径上保存第二份明细。
struct HistoryReport: Sendable {
    struct Slot: Identifiable, Sendable {
        let interval: DateInterval
        let bucket: HistoryBucket?
        var id: Date { interval.start }
        var isEmpty: Bool { bucket == nil }
    }

    let period: HistoryPeriod
    var range: DateInterval { period.range }
    var singleDay: Bool { period.dayCount == 1 }
    let summary: UsageSummary
    let slots: [Slot]
    let comparison: Comparison
    let storageBytes: UInt64
    var events: [LoadEvent]

    struct Comparison: Sendable {
        let current: [HistoryBucket]
        let previous: [HistoryBucket]
        let daily: Bool
    }

    /// 只为坐标轴保留空位；没有记录的日期不产生数值。
    static func slots(hours: [HourlyBucket], range: DateInterval, singleDay: Bool,
                      daily: [HistoryBucket] = [], calendar: Calendar = .current) -> [Slot] {
        let buckets = singleDay ? hours.map(HistoryBucket.init(hour:)) : daily
        let byStart = Dictionary(uniqueKeysWithValues: buckets.filter { $0.coveredSeconds > 0 }.map { ($0.start, $0) })
        var result: [Slot] = []
        var start = range.start
        while start < range.end {
            guard let interval = calendar.dateInterval(of: singleDay ? .hour : .day, for: start),
                  interval.end > start else { break }
            result.append(Slot(interval: interval, bucket: byStart[start]))
            start = interval.end
        }
        return result
    }

    static func compare(_ hours: [HourlyBucket], with previous: [HourlyBucket], selection: HistorySelection,
                        now: Date, calendar: Calendar = .current) -> (current: [HourlyBucket], previous: [HourlyBucket]) {
        HistoryPeriod(selection, now: now, calendar: calendar).matchedHours(hours, previous, now: now)
    }

    static func load(store: HistoryStore, selection: HistorySelection, now: Date = Date()) -> Self {
        let period = HistoryPeriod(selection, now: now)
        let range = period.range
        let summary = store.summary(from: range.start, to: min(now, range.end))
        let previous = store.summary(from: period.previous.start, to: period.previous.end)
        // 若任一侧已归档，统一按完整自然日配对，不能用一天的总量比较一个小时。
        let comparison: Comparison
        if summary.hasArchivedDays || previous.hasArchivedDays {
            let pairs = period.matchedDays(summary.daily, previous.daily, now: now)
            comparison = Comparison(current: pairs.current, previous: pairs.previous, daily: true)
        } else {
            let pairs = compare(summary.hourly, with: previous.hourly, selection: selection, now: now)
            comparison = Comparison(current: pairs.current.map(HistoryBucket.init(hour:)),
                                    previous: pairs.previous.map(HistoryBucket.init(hour:)), daily: false)
        }
        return Self(period: period, summary: summary,
                    slots: slots(hours: summary.hourly, range: range, singleDay: period.dayCount == 1, daily: summary.daily),
                    comparison: comparison, storageBytes: store.storageBytes, events: store.events(in: range))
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
        aggregate(hours.map(HistoryBucket.init(hour:)), cores: cores)
    }

    func aggregate(_ buckets: [HistoryBucket], cores: Int = Self.cores) -> Double {
        var integral = 0.0, duration = 0.0
        for bucket in buckets where bucket.coveredSeconds > 0 {
            switch self {
            case .cpu: integral += bucket.cpuSeconds
            case .memory: integral += bucket.memoryBytesAverage * bucket.coveredSeconds
            case .network: integral += Double(bucket.networkTotal)
            }
            duration += bucket.coveredSeconds
        }
        if self == .network { return integral }
        guard duration > 0 else { return 0 }
        return self == .cpu ? min(1, integral / duration / Double(max(1, cores))) : integral / duration
    }

    func value(of bucket: HistoryBucket) -> Double {
        switch self {
        case .cpu: min(1, bucket.cpuSeconds / bucket.coveredSeconds / Double(Self.cores))
        case .memory: bucket.memoryBytesAverage
        case .network: Double(bucket.networkTotal)
        }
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
