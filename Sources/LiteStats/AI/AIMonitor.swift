import Foundation
import LiteStatsCore
import Observation
import Security

func aiText(_ zh: String, _ en: String) -> String { LanguageStore.shared.current == .chinese ? zh : en }

enum AITool: String, CaseIterable, Codable, Sendable {
    case codex, dsh
    var label: String { self == .codex ? "Codex" : "DSH NEXT" }
    var symbol: String { self == .codex ? "terminal" : "sparkles" }
}

struct AIAccount: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let tool: AITool
    var name: String
    var currency: String
    var visible = true
    var checkBalance = false
    var base = ""
    // Old DSH entries have no source field: keep their plugin, never infer a key.
    var useOfficialAPI: Bool?
    var usesPlugin: Bool { tool == .dsh && useOfficialAPI != true }
    var keyEndpoint: String { tool == .dsh ? "https://api.deepseek.com" : base }
    var rates = [String: AIPrice]()
    init(tool: AITool) {
        id = UUID(); self.tool = tool
        useOfficialAPI = tool == .dsh
        name = tool == .codex ? "Codex" : "DeepSeek"
        currency = tool == .codex ? "USD" : "CNY"
    }
    func money(_ value: Decimal?, estimate: Bool = false) -> String {
        guard let value else { return "—" }
        let number = NSDecimalNumber(decimal: value).doubleValue
        let prefix = (estimate ? "≈" : "") + (currency == "USD" ? "$" : "¥")
        let digits = number != 0 && abs(number) < 0.01 ? 4 : 2
        return prefix + String(format: "%.*f", digits, number)
    }
}

/// The OS keychain is the only persistent location for a user-provided relay key.
/// Bind it to the exact approved endpoint, not merely the account name.
enum AIRelay {
    enum Failure: Error { case key, http(Int), missingBridge }
    private static func query(_ account: AIAccount) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "LiteStats.AI.balance.\(account.id.uuidString)",
         kSecAttrAccount as String: account.keyEndpoint]
    }
    static func store(_ key: String, for account: AIAccount) throws {
        var fields = query(account)
        let value = [kSecValueData as String: Data(key.utf8)]
        fields.merge(value) { _, new in new }
        let result = SecItemAdd(fields as CFDictionary, nil)
        if result == errSecDuplicateItem {
            guard SecItemUpdate(query(account) as CFDictionary, value as CFDictionary) == errSecSuccess else { throw Failure.key }
        } else if result != errSecSuccess { throw Failure.key }
    }
    static func remove(_ account: AIAccount) throws {
        guard !account.usesPlugin && account.checkBalance else { return }
        let result = SecItemDelete(query(account) as CFDictionary)
        if result != errSecSuccess && result != errSecItemNotFound { throw Failure.key }
    }
    private static func load(_ account: AIAccount) throws -> String {
        var fields = query(account)
        fields[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(fields as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8) else { throw Failure.key }
        return key
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static func fetch(_ account: AIAccount, key: String = "") async throws -> AIBalance {
        try Task.checkCancellation()
        if account.usesPlugin {
            let file = URL.applicationSupportDirectory.appending(path: "LiteStats/dsh-balance.json")
            guard let handle = try? FileHandle(forReadingFrom: file) else { throw Failure.missingBridge }
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 65_537) ?? Data()
            return try AIBalance.decode(data, currency: account.currency, source: .plugin)
        }
        let url = try AIBalance.endpoint(account.keyEndpoint)
        let secret = try key.isEmpty ? load(account) : key
        guard !secret.isEmpty, !secret.contains(where: \.isWhitespace) else { throw Failure.key }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("LiteStats/1.0", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpShouldSetCookies = false; config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw AIBalance.Failure.response }
            data.append(byte)
        }
        return try AIBalance.decode(data, currency: account.currency, source: account.tool == .dsh ? .deepSeek : .generic)
    }
    static func message(_ error: Error) -> String {
        switch error {
        case Failure.missingBridge: aiText("未收到插件余额，可改用官方 API Key。", "No plugin balance. Try an official API key.")
        case Failure.key: aiText("请检查密钥和钥匙串权限。", "Check your key and Keychain access.")
        case Failure.http(let code): "HTTP \(code) · " + aiText("请检查服务地址和密钥。", "Check the URL and key.")
        case AIBalance.Failure.currency: aiText("账户币种不符。", "Currency mismatch.")
        case AIBalance.Failure.endpoint: aiText("请输入 HTTPS 基础地址，不含参数或密钥。", "Enter an HTTPS base URL without query or credentials.")
        case AIBalance.Failure.stale: aiText("DSH 余额已过期，请打开 DSH。", "Balance expired. Open DSH.")
        case AIBalance.Failure.inactive: aiText("账户不可用。", "Account inactive.")
        case AIBalance.Failure.response: aiText("余额格式与模板不符。", "Unexpected balance format.")
        default: aiText("查询失败，请检查网络。", "Balance unavailable. Check your connection.")
        }
    }
}

struct AISummary: Sendable {
    var today = AIQuantity(), yesterday = AIQuantity(), hour = AIQuantity()
    var balance: AIBalance?
    var sampledSpend: Decimal?
    var panelSpend: Decimal? { today.estimate ?? sampledSpend }
    var warning: String?
}
struct AIHistoryData: Sendable {
    let current, previous: AIReport
    let sampledSpend, previousSampledSpend: Decimal?
}

actor AICollector {
    private var activeReader: AIUsageLogReader?
    func pause() {
        activeReader = nil
        db = nil
    }
    private func invalidateCheckpoints() throws {
        let file = directory.appending(path: "ai-usage-stamps-v1.json")
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
    private var db: AIUsageStore?
    private let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "LiteStats/AI")) {
        self.directory = directory
    }
    private func storage() throws -> AIUsageStore {
        if let db { return db }
        if !FileManager.default.fileExists(atPath: directory.appending(path: "usage.sqlite").path) {
            try invalidateCheckpoints()
        }
        let storage = try AIUsageStore(directory: directory)
        self.db = storage
        return storage
    }
    func scan(_ accounts: [AIAccount]) throws -> Bool {
        try Task.checkCancellation()
        let store = try storage()
        let reader = activeReader ?? AIUsageLogReader(cacheDirectory: directory)
        activeReader = reader
        let events = reader.scan(tools: Set(accounts.map(\.tool.rawValue)))
        do {
            try Task.checkCancellation()
            try store.insert(events)
            reader.commit()
        } catch { activeReader = nil; throw error }
        return !events.isEmpty
    }
    func delete(_ account: AIAccount) throws {
        try invalidateCheckpoints()
        try storage().remove(tool: account.tool.rawValue, account: account.id)
        activeReader = nil
    }
    func record(_ balance: AIBalance, account: UUID) throws -> Decimal? {
        try Task.checkCancellation()
        let db = try storage()
        try db.record(balance, account: account)
        guard let day = Calendar.current.dateInterval(of: .day, for: Date()) else { return nil }
        return try db.sampledSpend(account: account, currency: balance.currency, range: day)
    }
    private func report(_ account: AIAccount, _ range: DateInterval) throws -> AIReport {
        try storage().report(tool: account.tool.rawValue, range: range, rates: account.rates,
                             deepSeek: account.tool == .dsh && account.currency == "CNY")
    }
    func summary(_ account: AIAccount, now: Date) throws -> AISummary {
        let today = Calendar.current.dateInterval(of: .day, for: now)!
        let previous = AIReport.previous(today, now: now)
        return try AISummary(today: report(account, DateInterval(start: today.start, end: now)).total,
                             yesterday: report(account, previous).total,
                             hour: report(account, DateInterval(start: now.addingTimeInterval(-3600), end: now)).total)
    }
    func history(_ account: AIAccount, range: DateInterval, previous: DateInterval) throws -> AIHistoryData {
        try Task.checkCancellation()
        let db = try storage()
        let current = try report(account, range)
        let fallback = current.total.estimate == nil
        return try AIHistoryData(current: current, previous: report(account, previous),
            sampledSpend: fallback ? db.sampledSpend(account: account.id, currency: account.currency, range: range) : nil,
            previousSampledSpend: fallback ? db.sampledSpend(account: account.id, currency: account.currency, range: previous) : nil)
    }
}

@Observable @MainActor
final class AIMonitor {
    static let shared = AIMonitor()
    private static let settingsKey = "ai.accounts.v1"
    private(set) var accounts = [AIAccount]()
    private(set) var summaries = [UUID: AISummary]()
    private(set) var enabled = false
    private(set) var revision = 0
    private(set) var scanning = false
    var errorNote: String?
    var visible: [AIAccount] { enabled ? accounts.filter(\.visible) : [] }
    var onLayout: (() -> Void)?
    var openHistory: ((UUID) -> Void)?
    let collector: AICollector
    init(collector: AICollector = AICollector(), accounts: [AIAccount] = [], summaries: [UUID: AISummary] = [:]) {
        self.collector = collector
        self.accounts = accounts
        self.summaries = summaries
        enabled = !accounts.isEmpty
    }
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var watchers: [DirectoryEvents] = []
    private(set) var balanceInterval = 60
    private var querying: Set<UUID> = []
    var refreshing: Bool { scanning || !querying.isEmpty }
    static let intervals = [30, 60, 300]
    func setInterval(_ seconds: Int) {
        guard Self.intervals.contains(seconds) else { return }
        balanceInterval = seconds
        UserDefaults.standard.set(seconds, forKey: "ai.balanceInterval")
        refresh()
    }
    func start() {
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let saved = try? JSONDecoder().decode([AIAccount].self, from: data) { accounts = saved }
        let interval = UserDefaults.standard.integer(forKey: "ai.balanceInterval")
        if Self.intervals.contains(interval) { balanceInterval = interval }
        enabled = UserDefaults.standard.bool(forKey: "ai.enabled")
        refresh()
    }
    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: "ai.enabled")
        if !value {
            summaries.removeAll()
            Task { await collector.pause() }
        }
        onLayout?(); refresh()
    }
    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(accounts), forKey: Self.settingsKey)
        onLayout?()
    }
    func save(_ account: AIAccount, key: String = "") throws {
        let old = accounts.first { $0.tool == account.tool }
        if !account.usesPlugin && account.checkBalance {
            _ = try AIBalance.endpoint(account.keyEndpoint)
            if !key.isEmpty { try AIRelay.store(key, for: account) }
            else if old?.checkBalance != true || old?.usesPlugin == true || old?.keyEndpoint != account.keyEndpoint { throw AIRelay.Failure.key }
        }
        if let old, old.keyEndpoint != account.keyEndpoint || account.usesPlugin || !account.checkBalance {
            do { try AIRelay.remove(old) }
            catch {
                if old.keyEndpoint != account.keyEndpoint { try? AIRelay.remove(account) }
                throw error
            }
        }
        if let i = accounts.firstIndex(where: { $0.tool == account.tool }) { accounts[i] = account }
        else { accounts.append(account) }
        summaries[account.id] = nil
        persist(); refresh()
    }
    func toggle(_ id: UUID) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[i].visible.toggle(); persist()
    }
    func reverseOrder() { accounts.reverse(); persist() }
    func remove(_ account: AIAccount) async {
        stopTasks()
        do {
            try AIRelay.remove(account)
            try await collector.delete(account)
            accounts.removeAll { $0.id == account.id }; summaries[account.id] = nil
            persist()
        } catch { errorNote = aiText("删除失败，请检查钥匙串或存储权限。", "Unable to remove account. Check Keychain and storage access.") }
        refresh()
    }
    private func stopTasks() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        watchers.removeAll()
        scanning = false
        querying.removeAll()
    }

    /// Coalesce bursts without starvation. A write during a scan queues exactly one more scan.
    private func updates(every seconds: Int, directories: [URL] = [],
                         accepts: @escaping @Sendable (String) -> Bool = { _ in true }) -> AsyncStream<Void> {
        let (stream, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        for folder in directories {
            if let watcher = DirectoryEvents(directory: folder, receive: { paths in
                if paths.contains(where: accepts) { signal.yield() }
            }) { watchers.append(watcher) }
        }
        signal.yield()
        tasks.append(Task {
            defer { signal.finish() }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                signal.yield()
            }
        })
        return stream
    }

    func refresh() {
        stopTasks()
        guard enabled, !accounts.isEmpty else { return }
        let folders = AIUsageLogReader.sessionDirectories(tools: Set(accounts.map(\.tool.rawValue)))
        let writes = updates(every: 30, directories: folders) { path in
            path.hasSuffix(".jsonl") || path.hasSuffix(".jsonl.zst") || path.hasSuffix(".jsonl.zstd")
        }
        tasks.append(Task(priority: .utility) { [self] in
            var lastScan = Date.distantPast
            for await _ in writes {
                if Task.isCancelled { return }
                scanning = true
                do {
                    let changed = try await collector.scan(accounts)
                    try Task.checkCancellation()
                    let now = Date()
                    if changed || !Calendar.current.isDate(lastScan, inSameDayAs: now) || now.timeIntervalSince(lastScan) >= 60 {
                        for account in accounts {
                            var next = try await collector.summary(account, now: now)
                            try Task.checkCancellation()
                            let old = summaries[account.id]
                            next.balance = old?.balance; next.warning = old?.warning
                            if let date = old?.balance?.date, Calendar.current.isDate(date, inSameDayAs: now) {
                                next.sampledSpend = old?.sampledSpend
                            }
                            summaries[account.id] = next
                        }
                        lastScan = now; revision &+= 1
                    }
                    errorNote = nil
                } catch {
                    if Task.isCancelled { return }
                    errorNote = aiText("AI 数据库不可用，请检查存储权限。", "AI database unavailable. Check storage permissions.")
                }
                scanning = false
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        })
        for account in accounts where account.checkBalance {
            let folders = account.usesPlugin ? [URL.applicationSupportDirectory.appending(path: "LiteStats")] : []
            let ticks = updates(every: account.usesPlugin ? 30 : balanceInterval, directories: folders) {
                $0.hasSuffix("/dsh-balance.json")
            }
            tasks.append(Task(priority: .utility) { [self] in
                for await _ in ticks {
                    if Task.isCancelled { return }
                    querying.insert(account.id)
                    do {
                        let value = try await AIRelay.fetch(account)
                        try Task.checkCancellation()
                        let old = summaries[account.id]?.balance
                        if old != value || summaries[account.id]?.warning != nil {
                            let spend = try await collector.record(value, account: account.id)
                            try Task.checkCancellation()
                            summaries[account.id, default: AISummary()].balance = value
                            summaries[account.id]?.sampledSpend = spend
                            summaries[account.id]?.warning = nil
                            revision &+= 1
                        }
                    } catch {
                        if Task.isCancelled { return }
                        summaries[account.id, default: AISummary()].warning = AIRelay.message(error)
                        if account.usesPlugin {
                            summaries[account.id]?.balance = nil
                            summaries[account.id]?.sampledSpend = nil
                        }
                    }
                    querying.remove(account.id)
                }
            })
        }
    }
}
