import CryptoKit
import Foundation

// Field names and replay rules: CC Switch v4.0.31, src-tauri/src/services/
// session_usage_{codex,dsh}.rs. Decode accounting fields only, never messages.
struct AIUsageLogRecord {
    var point: (date: Date, signature: Int)?
    var event: AIUsageEvent?
}

struct AIUsageLogParser {
    var session: String
    var parent: String?
    var forkTime: Date?
    private var hasMeta = false
    private var ordinalFork = false
    private var model = "unknown"
    private var high = Tokens()
    private var previous: Snapshot?
    private var lanes = [String: Snapshot]()
    private var compaction: AIUsageEvent?
    private let decoder = JSONDecoder()

    init(session: String) { self.session = session }

    private static let keys = ["token_count", "session_meta", "turn_context", "thread_settings_applied", "token_usage_record"]
        .map { Data("\"\($0)\"".utf8) }
    private static let usageKey = Data("\"usage\"".utf8)

    mutating func parse(_ line: Data, dsh: Bool) -> AIUsageLogRecord? {
        if dsh {
            guard line.range(of: Self.usageKey) != nil,
                  let row = try? decoder.decode(DSHRow.self, from: line), row.type == "assistant/message",
                  let event = row.event else { return nil }
            return AIUsageLogRecord(event: event)
        }
        guard Self.keys.contains(where: { line.range(of: $0) != nil }),
              let row = try? decoder.decode(CodexRow.self, from: line) else { return nil }
        let p = row.payload
        switch row.type {
        case "session_meta" where !hasMeta:
            hasMeta = true
            session = (clean(p.id) ?? clean(p.thread_id) ?? clean(p.threadId) ?? session).lowercased()
            parent = (clean(p.forked_from_id) ?? clean(p.source?.parent))?.lowercased()
            forkTime = row.date
            if let boundary = p.forked_from_ordinal_exclusive {
                ordinalFork = boundary > 0 && boundary == row.ordinal
            }
        case "turn_context":
            setModel(p.model ?? p.info?.model)
        case "event_msg" where p.type == "thread_settings_applied":
            setModel(p.thread_settings?.model)
        case "token_usage_record":
            compaction = nil
            if let usage = p.usage?.tokens, !usage.empty, let date = row.date {
                compaction = usage.event(key: p.response_id ?? "\(session):\(date.timeIntervalSince1970):\(usage)",
                                         model: model, date: date)
            }
        case "event_msg" where p.type == "token_count":
            guard let info = p.info, let date = row.date else { return nil }
            setModel(info.model ?? info.model_name ?? p.model)
            let signature = Snapshot(total: info.total_token_usage?.tokens, last: info.last_token_usage?.tokens)
            guard signature.total != nil || signature.last != nil else { return nil }
            // An ordinal-based fork can start after a finished parent without
            // copying any history. Require an exact post-fork request first.
            if ordinalFork, let forkTime, date > forkTime, signature.last != nil { parent = nil }
            ordinalFork = false
            let source = clean(p.rate_limits?.limit_id) ?? ""
            let duplicate = signature.total != nil && (previous == signature || lanes[source] == signature)
            previous = signature
            if signature.total != nil { lanes[source] = signature }
            // Independent rate-limit lanes may interleave. Exact per-request
            // values win; only fall back to session-wide cumulative deltas.
            let delta = signature.last ?? signature.total?.subtracting(high)
            if let total = signature.total { high.advance(total) }
            var record = AIUsageLogRecord(point: (date, signature.hashValue))
            if signature.last?.empty == true, let compaction {
                record.event = compaction
            } else if !duplicate, let delta, !delta.empty {
                let key = "\(session):\(row.timestamp ?? ""):\(signature.key)"
                record.event = delta.event(key: key, model: model, date: date)
            }
            compaction = nil
            return record
        default: break
        }
        return AIUsageLogRecord()
    }

    private mutating func setModel(_ name: String?) {
        guard let name = clean(name) else { return }
        model = name.split(separator: "/").last.map(String.init) ?? name
    }
}

private func clean(_ value: String?) -> String? {
    guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !text.isEmpty, text.utf8.count <= 256 else { return nil }
    return text
}

// CryptoKit is part of macOS. Don't expose raw session IDs, filenames or message IDs.
private func eventID(_ tool: String, _ key: String) -> String {
    tool + ":" + Data(SHA256.hash(data: Data(key.utf8)).prefix(16)).base64EncodedString()
}

private struct DSHRow: Decodable {
    struct Body: Decodable {
        struct Message: Decodable {
            struct Source: Decodable { let model: String? }
            let id: String?
            let source: Source?
        }
        struct Usage: Decodable {
            let inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens: Int64?
        }
        let turn, step: Int64?
        let usage: Usage
        let message: Message?
    }
    let type: String, time: Int64, data: Body

    var event: AIUsageEvent? {
        let usage = data.usage
        // DSH reports disjoint counts. Writes are fresh input, not cache hits.
        let input = usage.inputTokens ?? 0, write = usage.cacheWriteTokens ?? 0
        let output = usage.outputTokens ?? 0, cached = usage.cacheReadTokens ?? 0
        guard [input, write, output, cached].allSatisfy(validCount), validCount(input + write),
              input + write + output + cached > 0,
              time > 0, time < 253_402_300_800_000 else { return nil }
        let model = clean(data.message?.source?.model) ?? "unknown"
        // A DSH fork copies messages verbatim. The identity must not include the session.
        let fallback = "\(time):\(data.turn ?? -1):\(data.step ?? -1):\(model):\(input):\(write):\(cached):\(output)"
        let key = clean(data.message?.id).map { "id:" + $0 } ?? "usage:" + fallback
        return AIUsageEvent(id: eventID("dsh", key), tool: "dsh", model: model,
                            date: Date(timeIntervalSince1970: Double(time) / 1000),
                            input: input + write, output: output, cached: cached)
    }
}

private func validCount(_ n: Int64) -> Bool { (0...1_000_000_000_000).contains(n) }

private struct Tokens: Hashable, CustomStringConvertible {
    var input: Int64 = 0, output: Int64 = 0, cached: Int64 = 0
    var empty: Bool { input == 0 && output == 0 }
    var description: String { "\(input),\(output),\(cached)" }
    func subtracting(_ other: Self) -> Self {
        Self(input: max(0, input - other.input), output: max(0, output - other.output),
             cached: max(0, cached - other.cached))
    }
    mutating func advance(_ total: Self) {
        input = max(input, total.input)
        output = max(output, total.output)
        cached = max(cached, total.cached)
    }
    func event(key: String, model: String, date: Date) -> AIUsageEvent {
        // Codex input includes cache hits; output already includes reasoning.
        let hit = min(input, cached)
        return AIUsageEvent(id: eventID("codex", key), tool: "codex", model: model, date: date,
                            input: input - hit, output: output, cached: hit)
    }
}

private struct Snapshot: Hashable {
    let total, last: Tokens?
    var key: String { (total?.description ?? "-") + ":" + (last?.description ?? "-") }
}

private struct CodexRow: Decodable {
    struct Counters: Decodable {
        let input_tokens, output_tokens, cached_input_tokens, cache_read_input_tokens: Int64?
        var tokens: Tokens? {
            guard input_tokens != nil || output_tokens != nil else { return nil }
            let tokens = Tokens(input: input_tokens ?? 0, output: output_tokens ?? 0,
                                cached: cached_input_tokens ?? cache_read_input_tokens ?? 0)
            return [tokens.input, tokens.output, tokens.cached].allSatisfy(validCount) ? tokens : nil
        }
    }
    struct Info: Decodable {
        let model, model_name: String?
        let total_token_usage, last_token_usage: Counters?
    }
    struct Payload: Decodable {
        struct Source: Decodable {
            struct Agent: Decodable {
                struct Spawn: Decodable { let parent_thread_id: String? }
                let thread_spawn: Spawn?
            }
            let parent: String?
            enum Key: CodingKey { case subagent }
            init(from decoder: Decoder) throws {
                // Normal sessions also use a plain string here (e.g. "cli").
                let fields = try? decoder.container(keyedBy: Key.self)
                parent = try? fields?.decode(Agent.self, forKey: .subagent).thread_spawn?.parent_thread_id
            }
        }
        struct Limits: Decodable { let limit_id: String? }
        struct Settings: Decodable { let model: String? }
        let id, thread_id, threadId, forked_from_id, type, model, response_id: String?
        let forked_from_ordinal_exclusive: Int64?
        let source: Source?
        let thread_settings: Settings?
        let rate_limits: Limits?
        let info: Info?
        let usage: Counters?
    }
    let type: String, timestamp: String?, ordinal: Int64?, payload: Payload
    var date: Date? {
        guard let timestamp else { return nil }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: timestamp.contains(".")).parse(timestamp)
    }
}
