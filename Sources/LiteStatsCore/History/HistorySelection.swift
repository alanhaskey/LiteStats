import Foundation

/// 选择器的两端都包含在内；查询统一使用本地自然日的 [start, end)。
public enum HistorySelection: Hashable, Sendable {
    case today, yesterday, last7Days, last30Days, thisMonth, thisYear
    case day(Date)
    case custom(start: Date, end: Date)

    public func range(now: Date, calendar: Calendar = .current) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        func offset(_ days: Int) -> Date {
            calendar.date(byAdding: .day, value: days, to: today) ?? today
        }
        let first: Date, last: Date
        switch self {
        case .today: first = today; last = today
        case .yesterday: first = offset(-1); last = first
        case .last7Days: first = offset(-6); last = today
        case .last30Days: first = offset(-29); last = today
        case .thisMonth: first = calendar.dateInterval(of: .month, for: today)?.start ?? today; last = today
        case .thisYear: first = calendar.dateInterval(of: .year, for: today)?.start ?? today; last = today
        case .day(let date): first = date; last = date
        case .custom(let start, let end): first = min(start, end); last = max(start, end)
        }
        return DateInterval(start: calendar.startOfDay(for: first),
                            end: calendar.dateInterval(of: .day, for: last)?.end ?? last)
    }
}

/// 按自然日而非固定秒数回退。月初、年初也可能只选中了一个自然日。
public struct HistoryPeriod: Sendable {
    public let range: DateInterval
    public let previous: DateInterval
    public let dayCount: Int
    private let calendar: Calendar

    public init(_ selection: HistorySelection, now: Date, calendar: Calendar = .current) {
        self.calendar = calendar
        range = selection.range(now: now, calendar: calendar)
        dayCount = max(1, calendar.dateComponents([.day], from: range.start, to: range.end).day ?? 1)
        let start = calendar.date(byAdding: .day, value: -dayCount, to: range.start) ?? range.start
        previous = DateInterval(start: calendar.startOfDay(for: start), end: range.start)
    }

    public func matchedHours(_ current: [HourlyBucket], _ prior: [HourlyBucket], now: Date)
        -> (current: [HourlyBucket], previous: [HourlyBucket]) {
        matched(current, prior, now: now, unit: .hour, start: \.hourStart) { ($0.coveredSeconds ?? 3600) > 0 }
    }

    public func matchedDays(_ current: [HistoryBucket], _ prior: [HistoryBucket], now: Date)
        -> (current: [HistoryBucket], previous: [HistoryBucket]) {
        matched(current, prior, now: now, unit: .day, start: \.start) { $0.coveredSeconds > 0 }
    }

    /// 只比较两边都有记录且已经结束的同一时段。夏令时缺失的小时不顺延，重复小时不复用对侧记录。
    private func matched<T>(_ current: [T], _ prior: [T], now: Date, unit: Calendar.Component,
                            start: KeyPath<T, Date>, valid: (T) -> Bool) -> (current: [T], previous: [T]) {
        var available: [Date: T] = [:]
        for item in prior where valid(item) { available[item[keyPath: start]] = item }
        var result: ([T], [T]) = ([], [])
        for item in current where valid(item) {
            let date = item[keyPath: start]
            guard date >= range.start, date < range.end,
                  let end = calendar.dateInterval(of: unit, for: date)?.end, end <= now,
                  let shifted = calendar.date(byAdding: .day, value: -dayCount, to: date),
                  unit == .day || calendar.component(.hour, from: date) == calendar.component(.hour, from: shifted),
                  let match = available.removeValue(forKey: unit == .day ? calendar.startOfDay(for: shifted) : shifted)
            else { continue }
            result.0.append(item)
            result.1.append(match)
        }
        return result
    }
}
