import Foundation
import Testing
@testable import LiteStatsCore

@Suite("AI 原生余额与本机用量") struct AIUsageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func decode(_ json: String, bridge: Bool = false) throws -> AIBalance {
        try AIBalance.decode(Data(json.utf8), currency: bridge ? "CNY" : "USD", source: bridge ? .plugin : .generic, now: now)
    }
    @Test func relay() throws {
        #expect(try AIBalance.endpoint("https://example.com/v1/").absoluteString == "https://example.com/v1/user/balance")
        for input in ["http://example.com", "https://u:p@example.com", "https://example.com?q=123", "https://example.com#key", ""] {
            #expect(throws: AIBalance.Failure.endpoint) { try AIBalance.endpoint(input) }
        }
        #expect(try decode(#"{"balance":0}"#).amount == 0)
        #expect(try decode(#"{"balance":"-0.03456","is_active":true}"#).amount == Decimal(-3456) / 100000)
        #expect(throws: AIBalance.Failure.inactive) { try decode(#"{"balance":41,"is_active":false}"#) }
        #expect(throws: AIBalance.Failure.currency) { try decode(#"{"balance":1,"currency":"CNY"}"#) }
        for input in ["{}", #"{"balance":"12usd"}"#, #"{"balance":false}"#, #"{"balance":null}"#, #"{"balance":"NaN"}"#] {
            #expect(throws: AIBalance.Failure.response) { try decode(input) }
        }
    }
    @Test func officialDeepSeekWallet() throws {
        let data = Data(#"{"is_available":true,"balance_infos":[{"currency":"USD","topped_up_balance":"9.30"},{"currency":"CNY","total_balance":"27.55","granted_balance":"20.00","topped_up_balance":"7.55"}]}"#.utf8)
        #expect(try AIBalance.decode(data, currency: "CNY", source: .deepSeek).amount == Decimal(755) / 100)
        #expect(try AIBalance.decode(data, currency: "USD", source: .deepSeek).amount == Decimal(93) / 10)
        #expect(throws: AIBalance.Failure.currency) { try AIBalance.decode(data, currency: "EUR", source: .deepSeek) }
        #expect(throws: AIBalance.Failure.response) { try AIBalance.decode(data, currency: "CNY", source: .generic) }
        let empty = Data(#"{"is_available":false,"balance_infos":[{"currency":"CNY","topped_up_balance":"0.00"}]}"#.utf8)
        #expect(try AIBalance.decode(empty, currency: "CNY", source: .deepSeek).amount == 0)
    }
    @Test func sampledSpendSkipsTopUps() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let db = try AIUsageStore(directory: path), account = UUID()
        func spend(_ duration: Double) throws -> Decimal? {
            try db.sampledSpend(account: account, currency: "CNY", range: DateInterval(start: now, duration: duration))
        }
        for (i, cents) in [1000, 4000, 3865, 3865, 9000, 8300].enumerated() {
            let time = now.addingTimeInterval(Double(i))
            try db.record(AIBalance(amount: Decimal(cents) / 100, currency: "CNY", date: time), account: account)
        }
        #expect(try spend(1) == nil)
        #expect(try spend(2) == 0)
        #expect(try spend(3) == Decimal(135) / 100)
        #expect(try spend(6) == Decimal(835) / 100)
    }
    @Test func bridge() throws {
        let b = try decode(#"{"amount":"0E-16","currency":"CNY","timestamp":1800000000}"#, bridge: true)
        #expect(b.amount == 0 && b.date == now)
        #expect(throws: AIBalance.Failure.stale) { try decode(#"{"amount":"2","currency":"CNY","timestamp":1799999000}"#, bridge: true) }
        #expect(throws: AIBalance.Failure.stale) { try decode(#"{"amount":"2","currency":"CNY","timestamp":1800000800}"#, bridge: true) }
    }
    @Test func accounting() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let account = UUID()
        func event(_ id: String, _ model: String, _ delta: Double, _ tool: String = "codex") -> AIUsageEvent {
            AIUsageEvent(id: id, tool: tool, model: model, date: now.addingTimeInterval(delta), input: 1_000_000, output: 100_000, cached: 20_000)
        }
        let entries = [event("a", "first", 0), event("b", "second", 303), event("a", "other", 0, "dsh"), event("c", "future", 3600)]
        try AIUsageStore(directory: path).insert(entries)
        let db = try AIUsageStore(directory: path)
        try db.insert(entries)
        let range = DateInterval(start: now, duration: 3600)
        let price = AIPrice(input: 3, cached: 1, output: 10)
        let partial = try db.report(tool: "codex", range: range, rates: ["first": price], deepSeek: false)
        #expect(partial.total.tokens == 2_240_000 && partial.total.count == 2)
        #expect(partial.total.estimate == nil)
        #expect(partial.models["first"]?.estimate == Decimal(402) / 100)
        #expect(partial.boundaries.count == 12 && partial.trend.count == 2)
        let report = try db.report(tool: "codex", range: range, rates: ["*": price, "second": AIPrice(input: 0, cached: 0, output: 0)], deepSeek: false)
        #expect(report.total.estimate == Decimal(402) / 100)
        for i in [0, 100, 3600] {
            try db.record(AIBalance(amount: Decimal(i), currency: "CNY", date: now.addingTimeInterval(Double(i))), account: account)
        }
        #expect(try db.balance(account: account, currency: "CNY", range: range, first: true)?.amount == 0)
        #expect(try db.balance(account: account, currency: "CNY", range: range)?.amount == 100)
        #expect(try db.balance(account: account, currency: "USD", range: range) == nil)
        try db.remove(tool: "codex", account: account)
        #expect(try db.balance(account: account, currency: "CNY", range: range) == nil)
        #expect(try db.report(tool: "codex", range: range, rates: [:], deepSeek: false).total.count == 0)
        #expect(try db.report(tool: "dsh", range: range, rates: [:], deepSeek: true).total.count == 1)
    }
    @Test func periods() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let current = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 15, minute: 38)))
        let day = HistorySelection.today.range(now: current, calendar: calendar)
        let yesterday = AIReport.previous(day, now: current, calendar: calendar)
        #expect(calendar.component(.hour, from: yesterday.end) == 15 && calendar.component(.minute, from: yesterday.end) == 38)
        #expect(AIReport(range: day, calendar: calendar).boundaries.count == 23)
        let five = HistorySelection.custom(start: current.addingTimeInterval(-4 * 86400), end: current).range(now: current, calendar: calendar)
        #expect(AIReport(range: five, calendar: calendar).boundaries.count == 5)
        #expect(calendar.component(.day, from: AIReport.previous(five, now: current, calendar: calendar).end) == 3)
        let year = calendar.dateInterval(of: .year, for: current)!
        #expect(AIReport(range: year, calendar: calendar).boundaries.count == 12)
        let hour = DateInterval(start: current.addingTimeInterval(-3600), end: current)
        #expect(AIReport.previous(hour, now: current).end == hour.start)
    }
    @Test func tariff() throws {
        let peak = try Date("2026-12-17T10:20:00+08:00", strategy: .iso8601)
        #expect(AIPrice.deepSeek(model: "deepseek-v4-pro", at: peak)?.input == 9)
        #expect(AIPrice.deepSeek(model: "deepseek-v4-flash", at: peak.addingTimeInterval(2*3600))?.cached == Decimal(2) / 100)
        #expect(AIPrice.deepSeek(model: "unknown", at: peak) == nil)
    }
}
