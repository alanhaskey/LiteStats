import Foundation
import SQLite3

/// Used on the collector actor only. IDs, counters and model labels, never raw log lines.
public final class AIUsageStore {
    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    enum Failure: Error { case storage }

    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("usage.sqlite").path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle); throw Failure.storage
        }
        db = handle
        sqlite3_busy_timeout(db, 1000)
        try execute("""
        CREATE TABLE IF NOT EXISTS usage(tool TEXT, id TEXT, time REAL, model TEXT, input INTEGER,
            cached INTEGER, output INTEGER, PRIMARY KEY(tool,id)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS usage_time ON usage(tool,time);
        CREATE TABLE IF NOT EXISTS balances(account TEXT, time REAL, currency TEXT, value TEXT,
            PRIMARY KEY(account,time)) WITHOUT ROWID;
        """)
    }
    deinit { sqlite3_close(db) }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
    }
    private func statement<T>(_ sql: String, _ run: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        return try run(stmt)
    }
    private func write(_ s: OpaquePointer) throws {
        guard sqlite3_step(s) == SQLITE_DONE else { throw Failure.storage }
        sqlite3_reset(s)
    }
    public func insert(_ events: [AIUsageEvent]) throws {
        guard !events.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("INSERT OR IGNORE INTO usage VALUES(?,?,?,?,?,?,?)") { s in
                for e in events {
                    guard [e.input,e.cached,e.output].allSatisfy({ (0...1_000_000_000_000).contains($0) }) else { continue }
                    sqlite3_bind_text(s, 1, e.tool, -1, Self.transient)
                    sqlite3_bind_text(s, 2, e.id, -1, Self.transient)
                    sqlite3_bind_double(s, 3, e.date.timeIntervalSince1970)
                    sqlite3_bind_text(s, 4, String(e.model.prefix(160)), -1, Self.transient)
                    sqlite3_bind_int64(s, 5, e.input); sqlite3_bind_int64(s, 6, e.cached); sqlite3_bind_int64(s, 7, e.output)
                    try write(s)
                }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    public func report(tool: String, range: DateInterval, rates: [String: AIPrice], deepSeek: Bool) throws -> AIReport {
        try statement("SELECT time,model,input,cached,output FROM usage WHERE tool=? AND time>=? AND time<?") { s in
            sqlite3_bind_text(s, 1, tool, -1, Self.transient)
            sqlite3_bind_double(s, 2, range.start.timeIntervalSince1970)
            sqlite3_bind_double(s, 3, range.end.timeIntervalSince1970)
            var result = AIReport(range: range)
            while true {
                let rc = sqlite3_step(s)
                if rc == SQLITE_DONE { return result }
                guard rc == SQLITE_ROW, let label = sqlite3_column_text(s, 1) else { throw Failure.storage }
                let model = String(cString: label), date = Date(timeIntervalSince1970: sqlite3_column_double(s, 0))
                let price = rates[model] ?? rates["*"] ?? (deepSeek ? AIPrice.deepSeek(model: model, at: date) : nil)
                result.add(date: date, model: model, input: sqlite3_column_int64(s, 2), cached: sqlite3_column_int64(s, 3),
                           output: sqlite3_column_int64(s, 4), price: price)
            }
        }
    }
    public func record(_ balance: AIBalance, account: UUID) throws {
        try statement("INSERT OR IGNORE INTO balances VALUES(?,?,?,?)") { s in
            sqlite3_bind_text(s, 1, account.uuidString, -1, Self.transient)
            sqlite3_bind_double(s, 2, balance.date.timeIntervalSince1970)
            sqlite3_bind_text(s, 3, balance.currency, -1, Self.transient)
            sqlite3_bind_text(s, 4, NSDecimalNumber(decimal: balance.amount).stringValue, -1, Self.transient)
            try write(s)
        }
    }
    public func balance(account: UUID, currency: String, range: DateInterval, first: Bool = false) throws -> AIBalance? {
        try statement("SELECT time,value FROM balances WHERE account=? AND currency=? AND time>=? AND time<? ORDER BY time \(first ? "ASC" : "DESC") LIMIT 1") { s in
            sqlite3_bind_text(s, 1, account.uuidString, -1, Self.transient)
            sqlite3_bind_text(s, 2, currency, -1, Self.transient)
            sqlite3_bind_double(s, 3, range.start.timeIntervalSince1970)
            sqlite3_bind_double(s, 4, range.end.timeIntervalSince1970)
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW, let text = sqlite3_column_text(s, 1),
                  let value = Decimal(string: String(cString: text), locale: Locale(identifier: "en_US_POSIX")) else { throw Failure.storage }
            return AIBalance(amount: value, currency: currency, date: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)))
        }
    }
    /// Ignore increases rather than taking abs(net), which would count top-ups as usage.
    /// There is no bill for gaps between samples; require at least two observations.
    public func sampledSpend(account: UUID, currency: String, range: DateInterval) throws -> Decimal? {
        try statement("SELECT value FROM balances WHERE account=? AND currency=? AND time>=? AND time<? ORDER BY time") { s in
            sqlite3_bind_text(s, 1, account.uuidString, -1, Self.transient)
            sqlite3_bind_text(s, 2, currency, -1, Self.transient)
            sqlite3_bind_double(s, 3, range.start.timeIntervalSince1970)
            sqlite3_bind_double(s, 4, range.end.timeIntervalSince1970)
            var last: Decimal?, spend: Decimal?
            let locale = Locale(identifier: "en_US_POSIX")
            while true {
                let rc = sqlite3_step(s)
                if rc == SQLITE_DONE { return spend }
                guard rc == SQLITE_ROW, let text = sqlite3_column_text(s, 0),
                      let amount = Decimal(string: String(cString: text), locale: locale) else { throw Failure.storage }
                if let last { spend = (spend ?? 0) + max(0, last - amount) }
                last = amount
            }
        }
    }
    public func remove(tool: String, account: UUID) throws {
        try statement("DELETE FROM usage WHERE tool=?") { s in
            sqlite3_bind_text(s, 1, tool, -1, Self.transient); try write(s)
        }
        try statement("DELETE FROM balances WHERE account=?") { s in
            sqlite3_bind_text(s, 1, account.uuidString, -1, Self.transient); try write(s)
        }
    }
}
