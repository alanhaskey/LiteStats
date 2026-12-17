import Foundation

public struct AIPrice: Codable, Equatable, Sendable {
    public var input, cached, output: Decimal
    public init(input: Decimal, cached: Decimal, output: Decimal) {
        self.input = input; self.cached = cached; self.output = output
    }

    // Reference tariff, not a bill. The API does not publish the holiday calendar here.
    // https://api-docs.deepseek.com/zh-cn/quick_start/pricing/ (2026-12-17)
    public static func deepSeek(model: String, at date: Date) -> Self? {
        var china = Calendar(identifier: .gregorian)
        china.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let hour = china.component(.hour, from: date)
        let busy = (2...6).contains(china.component(.weekday, from: date)) &&
            ((9..<12).contains(hour) || (14..<18).contains(hour))
        let multiplier: Decimal = busy ? 2 : 1
        switch model.lowercased() {
        case "deepseek-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp":
            return Self(input: multiplier, cached: multiplier / 50, output: 4 * multiplier)
        case "deepseek-v4-pro":
            return Self(input: 45 * multiplier / 10, cached: 15 * multiplier / 100, output: 135 * multiplier / 10)
        default: return nil
        }
    }
}

public struct AIQuantity: Sendable {
    public private(set) var input: Int64 = 0, cached: Int64 = 0, output: Int64 = 0
    public private(set) var count = 0
    public var tokens: Int64 { input + cached + output }
    public private(set) var estimate: Decimal?
    public init() {}
    mutating func add(input: Int64, cached: Int64, output: Int64, price: AIPrice?) {
        self.input += input; self.cached += cached; self.output += output
        if let price, count == 0 || estimate != nil {
            let charge = price.input * Decimal(input) + price.cached * Decimal(cached) + price.output * Decimal(output)
            estimate = (estimate ?? 0) + charge / 1_000_000
        } else { estimate = nil } // Never pass off a partially priced sum as the total.
        count += 1
    }
}

public struct AIReport: Sendable {
    public private(set) var total = AIQuantity()
    public private(set) var models: [String: AIQuantity] = [:]
    public private(set) var trend: [Date: AIQuantity] = [:]
    public let range: DateInterval
    public enum Grain: Sendable { case fiveMinutes, hour, day, week, month, year }
    public let grain: Grain
    public let boundaries: [Date]
    public init(range: DateInterval, calendar: Calendar = .current) {
        self.range = range
        let days = calendar.dateComponents([.day], from: range.start, to: range.end).day ?? 0
        let step: DateComponents
        switch days {
        case _ where range.duration <= 3600: grain = .fiveMinutes; step = DateComponents(minute: 5)
        case 0...1: grain = .hour; step = DateComponents(hour: 1)
        case 2...31: grain = .day; step = DateComponents(day: 1)
        case 32...120: grain = .week; step = DateComponents(day: 7)
        case 121...730: grain = .month; step = DateComponents(month: 1)
        default: grain = .year; step = DateComponents(year: 1)
        }
        var dates = [Date]()
        var start = range.start
        while start < range.end {
            dates.append(start)
            let base: Date
            switch grain {
            case .month: base = calendar.dateInterval(of: .month, for: start)?.start ?? start
            case .year: base = calendar.dateInterval(of: .year, for: start)?.start ?? start
            default: base = start
            }
            guard let next = calendar.date(byAdding: step, to: base), next > start else { break }
            start = next
        }
        boundaries = dates
    }
    mutating func add(date: Date, model: String, input: Int64, cached: Int64, output: Int64, price: AIPrice?) {
        guard date >= range.start, date < range.end, let slot = boundaries.last(where: { $0 <= date }) else { return }
        total.add(input: input, cached: cached, output: output, price: price)
        models[model, default: AIQuantity()].add(input: input, cached: cached, output: output, price: price)
        trend[slot, default: AIQuantity()].add(input: input, cached: cached, output: output, price: price)
    }

    /// Half-open intervals, with the same local wall-clock cutoff on both sides.
    public static func previous(_ range: DateInterval, now: Date, period: Calendar.Component = .day,
                                calendar: Calendar = .current) -> DateInterval {
        if range.duration <= 3600 { return DateInterval(start: range.start.addingTimeInterval(-range.duration), end: range.start) }
        let delta = period == .day ? -max(1, calendar.dateComponents([.day], from: range.start, to: range.end).day ?? 1) : -1
        let start = calendar.date(byAdding: period, value: delta, to: range.start) ?? range.start
        let cutoff = min(now, range.end)
        let end = calendar.date(byAdding: period, value: delta, to: cutoff) ?? start
        return DateInterval(start: start, end: max(start, min(end, range.start)))
    }
}

public struct AIBalance: Codable, Sendable, Equatable {
    public let amount: Decimal
    public let currency: String
    public let date: Date
    public init(amount: Decimal, currency: String, date: Date) {
        self.amount = amount; self.currency = currency; self.date = date
    }
    public enum Failure: Error { case endpoint, response, inactive, currency, stale }
    public static func endpoint(_ base: String) throws -> URL {
        guard let parts = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url else { throw Failure.endpoint }
        return url.appending(path: "user/balance")
    }
    public enum Source { case generic, deepSeek, plugin }
    public static func decode(_ data: Data, currency: String, source: Source, now: Date = Date()) throws -> Self {
        struct Amount: Decodable {
            let value: Decimal
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let number = try? container.decode(Decimal.self) { value = number }
                else {
                    let raw = try container.decode(String.self)
                    guard raw.wholeMatch(of: /-?([0-9]{1,20}(\.[0-9]{0,18})?|\.[0-9]{1,18})([eE][+-]?[0-9]{1,2})?/) != nil,
                          let number = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { throw Failure.response }
                    value = number
                }
            }
        }
        struct Wallet: Decodable {
            let currency: String
            let topped_up_balance: Amount
        }
        struct Response: Decodable {
            var balance, amount: Amount?
            var currency: String?
            var timestamp: Double?
            var is_active, success: Bool?
            var balance_infos: [Wallet]?
        }
        guard data.count <= 65_536, let response = try? JSONDecoder().decode(Response.self, from: data) else { throw Failure.response }
        if source == .deepSeek {
            // Match the Host bridge's paid wallet. Switching paths must not count grants as spending.
            guard let wallets = response.balance_infos, !wallets.isEmpty else { throw Failure.response }
            guard let wallet = wallets.first(where: { $0.currency.uppercased() == currency }) else { throw Failure.currency }
            return Self(amount: wallet.topped_up_balance.value, currency: currency, date: now)
        }
        guard let value = (source == .plugin ? response.amount : response.balance)?.value else { throw Failure.response }
        guard response.is_active != false, response.success != false else { throw Failure.inactive }
        if let unit = response.currency, currency != unit.uppercased() { throw Failure.currency }
        var date = now
        if source == .plugin {
            guard response.currency != nil, let stamp = response.timestamp else { throw Failure.response }
            date = Date(timeIntervalSince1970: stamp)
            guard (-60...900).contains(now.timeIntervalSince(date)) else { throw Failure.stale }
        }
        return Self(amount: value, currency: currency, date: date)
    }
}
