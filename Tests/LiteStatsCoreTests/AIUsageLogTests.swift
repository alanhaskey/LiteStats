import Foundation
import Testing
@testable import LiteStatsCore

// All readers use isolated synthetic homes, including the restart tests.
private final class Logs {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var cache: URL { root.appendingPathComponent("cache") }
    var codex: URL { root.appendingPathComponent("codex") }
    var dsh: URL { root.appendingPathComponent("dsh") }
    var rollout: URL { codex.appendingPathComponent("sessions/2026/07/10/rollout-synthetic.jsonl") }
    var session: URL { dsh.appendingPathComponent("sessions/project/session-synthetic/session.v4.jsonl") }
    func reader() -> AIUsageLogReader { AIUsageLogReader(codexHome: codex, dshHome: dsh, cacheDirectory: cache) }
    func write(_ bytes: Data, to path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: path)
    }
    func write(_ text: String, to path: URL) throws { try write(Data(text.utf8), to: path) }
    func append(_ bytes: Data, to path: URL) throws {
        let handle = try FileHandle(forWritingTo: path)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: bytes)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
}

private let meta = #"{"timestamp":"2026-07-10T03:00:00Z","type":"session_meta","payload":{"id":"private-parent","source":"cli"}}"# + "\n"
private let context = #"{"type":"turn_context","payload":{"model":"openai/gpt-test"}}"# + "\n"
private func usage(_ input: Int, _ hit: Int, _ output: Int) -> String {
    #"{"input_tokens":\#(input),"cached_input_tokens":\#(hit),"output_tokens":\#(output),"reasoning_output_tokens":3}"#
}
private func count(_ second: Int, total: String = "null", last: String = "null", lane: String = "a") -> String {
    #"{"timestamp":"2026-07-10T03:00:0\#(second).123Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"\#(lane)"},"info":{"total_token_usage":\#(total),"last_token_usage":\#(last)}}}"# + "\n"
}
private func message(_ id: String) -> String {
    #"{"type":"assistant/message","time":1792746645334,"data":{"turn":1,"step":1,"message":{"id":"\#(id)","source":{"model":"deepseek-flash"},"content":"private-text"},"usage":{"inputTokens":9,"outputTokens":12,"cacheReadTokens":100,"cacheWriteTokens":2}}}"# + "\n"
}

@Suite("AIUsageLog: independent local logs")
struct AIUsageLogTests {
    @Test func cumulativeAndPartialAppend() throws {
        let files = Logs(), first = usage(100, 60, 12)
        let next = count(3, total: usage(150, 85, 24), last: "{}")
        let change = #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-next"}}}"# + "\n"
        try files.write(meta + context + count(1, total: first) + count(2, total: first) + change + next.prefix(110), to: files.rollout)
        let reader = files.reader(), events = reader.scan(tools: ["codex"])
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(event.tool == "codex" && event.model == "gpt-test")
        #expect(event.input == 40 && event.cached == 60 && event.output == 12)
        #expect(reader.scan(tools: ["codex"]).isEmpty)
        try files.append(Data(next.dropFirst(110).dropLast().utf8), to: files.rollout)
        let delta = try #require(reader.scan(tools: ["codex"]).first)
        #expect(delta.input == 25 && delta.cached == 25 && delta.output == 12)
        #expect(delta.model == "gpt-next")
        try files.append(Data("\n".utf8), to: files.rollout)
        #expect(reader.scan(tools: ["codex"]).isEmpty)
    }

    @Test func lastWinsAcrossLanesAndCacheIsClamped() throws {
        let files = Logs(), a = usage(500, 200, 90), b = usage(900, 400, 200)
        let exact = #"{"input_tokens":12,"cache_read_input_tokens":20,"output_tokens":7}"#
        let part = count(1, total: a, last: exact) + count(2, total: a, last: exact, lane: "b")
        let more = count(3, total: b, last: usage(15, 2, 9), lane: "b") + count(4, total: a, last: exact)
        let separate = count(5, last: exact) + count(6, last: exact, lane: "b")
        try files.write(meta + part + more + separate, to: files.rollout)
        let events = files.reader().scan(tools: ["codex"])
        #expect(events.map(\.input) == [0, 13, 0, 0])
        #expect(events.map(\.cached) == [12, 2, 12, 12])
        #expect(events.map(\.output) == [7, 9, 7, 7])
    }

    @Test func remoteCompactionAcrossPolls() throws {
        let files = Logs(), amount = usage(40, 10, 7)
        let record = #"{"timestamp":"2026-07-10T03:00:00Z","type":"token_usage_record","payload":{"response_id":"r","usage":\#(amount)}}"# + "\n"
        try files.write(meta + context + record, to: files.rollout)
        let reader = files.reader()
        #expect(reader.scan(tools: ["codex"]).isEmpty)
        try files.append(Data(count(1, last: usage(0, 0, 0)).utf8), to: files.rollout)
        #expect(reader.scan(tools: ["codex"]).map(\.input) == [30])
        try files.append(Data((record + count(2, last: amount)).utf8), to: files.rollout)
        #expect(reader.scan(tools: ["codex"]).map(\.input) == [30])
    }

    @Test(arguments: [true, false]) func replayAfterRestart(spawn: Bool) throws {
        let files = Logs(), prefix = usage(100, 90, 10)
        let parent = files.codex.appendingPathComponent("archived_sessions/rollout-parent.jsonl")
        try files.write(meta + count(1, total: prefix), to: parent)
        let initial = files.reader()
        #expect(initial.scan(tools: ["codex"]).count == 1)
        initial.commit()
        let relation = spawn ? #""source":{"subagent":{"thread_spawn":{"parent_thread_id":"private-parent"}}}"# : #""forked_from_id":"private-parent""#
        let child = #"{"type":"session_meta","timestamp":"2026-07-10T03:00:04Z","payload":{"id":"child",\#(relation)}}"# + "\n"
        try files.write(child + count(5, total: prefix) + count(6, total: usage(150, 110, 15)), to: files.rollout)
        let restarted = files.reader()
        let events = restarted.scan(tools: ["codex"])
        #expect(events.map(\.input) == [30])
        #expect(events.map(\.cached) == [20])
        restarted.commit()
        #expect(files.reader().scan(tools: ["codex"]).isEmpty)
    }

    @Test func missingParentAndOrdinalFork() throws {
        let files = Logs(), prefix = usage(100, 90, 10)
        let child = #"{"type":"session_meta","timestamp":"2026-07-10T03:00:04Z","payload":{"id":"child","forked_from_id":"private-parent"}}"# + "\n"
        try files.write(child + count(5, total: prefix) + count(6, total: usage(150, 110, 15)), to: files.rollout)
        let reader = files.reader()
        #expect(reader.scan(tools: ["codex"]).isEmpty)
        reader.commit()
        try files.write(meta + count(1, total: prefix), to: files.codex.appendingPathComponent("archived_sessions/rollout-archived.jsonl"))
        #expect(reader.scan(tools: ["codex"]).map(\.input).sorted() == [10, 30])
        let ordinal = #"{"type":"session_meta","timestamp":"2026-07-10T03:00:04Z","ordinal":12,"payload":{"id":"new","forked_from_id":"missing","forked_from_ordinal_exclusive":12}}"# + "\n"
        try files.write(ordinal + count(7, total: prefix, last: usage(24, 10, 3)), to: files.rollout)
        #expect(reader.scan(tools: ["codex"]).map(\.input) == [14])
    }

    @Test func dshLayoutFilteringAndDedup() throws {
        let files = Logs(), text = message("private-message") + message("")
        try files.write(text, to: files.session)
        try files.write(text, to: files.dsh.appendingPathComponent("sessions/project/branch/session.v5.jsonl"))
        try files.write(message("ignored"), to: files.dsh.appendingPathComponent("sessions/session.v4.jsonl"))
        try files.write(message("ignored"), to: files.session.deletingLastPathComponent().appendingPathComponent("other.jsonl"))
        let reader = files.reader()
        #expect(reader.scan(tools: ["codex", "other"]).isEmpty)
        let events = reader.scan(tools: ["dsh"])
        #expect(events.count == 2)
        let event = try #require(events.first)
        #expect(event.tool == "dsh" && event.model == "deepseek-flash")
        #expect(event.input == 11 && event.cached == 100 && event.output == 12)
        #expect(abs(event.date.timeIntervalSince1970 - 1792746645.334) < 0.0001)
        #expect(!String(decoding: try JSONEncoder().encode(events), as: UTF8.self).contains("private"))
        try files.append(Data(message("new").dropLast().utf8), to: files.session)
        #expect(reader.scan(tools: ["dsh"]).isEmpty)
        try files.append(Data([10]), to: files.session)
        #expect(reader.scan(tools: ["dsh"]).count == 1)
    }

    @Test func commitRestartAndRewrite() throws {
        let files = Logs(), line = count(1, total: usage(20, 3, 9))
        try files.write(meta + line, to: files.rollout)
        try files.write(message("one"), to: files.session)
        let tools: Set<String> = ["codex", "dsh"]
        let first = files.reader().scan(tools: tools)
        #expect(!FileManager.default.fileExists(atPath: files.cache.path))
        let retry = files.reader()
        #expect(retry.scan(tools: tools).map(\.id) == first.map(\.id))
        retry.commit()
        let cache = files.cache.appendingPathComponent("ai-usage-stamps-v1.json")
        let encoded = try String(contentsOf: cache, encoding: .utf8)
        #expect(!encoded.contains("private") && !encoded.contains("synthetic") && !encoded.contains(files.root.path))
        let restarted = files.reader()
        #expect(restarted.scan(tools: tools).isEmpty)
        try files.write(message("two"), to: files.session)
        #expect(restarted.scan(tools: ["dsh"]).count == 1)
        restarted.commit()
        #expect(files.reader().scan(tools: tools).isEmpty)
        try files.write("bad cache", to: cache)
        #expect(files.reader().scan(tools: tools).count == 2)
    }

    @Test func cancellationNeverCheckpoints() async throws {
        let files = Logs()
        try files.write(message("one"), to: files.session)
        let reader = files.reader()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return reader.scan(tools: ["dsh"])
        }
        #expect(await task.value.isEmpty)
        reader.commit()
        #expect(!FileManager.default.fileExists(atPath: files.cache.path))
        #expect(files.reader().scan(tools: ["dsh"]).count == 1)
    }

    @Test func junkOversizedRecordsAndSymlinks() throws {
        let files = Logs()
        // Keep this oversized record on disk: constructing several 8 MiB strings
        // in the shared test process distorts the concurrent sensor RSS checks.
        try files.write("not json\n", to: files.session)
        let file = try FileHandle(forWritingTo: files.session)
        try file.seekToEnd()
        let block = Data(repeating: 120, count: 65536)
        for _ in 0..<128 { try file.write(contentsOf: block) }
        try file.write(contentsOf: Data(("x" + message("not-a-record") + message("ok")).utf8))
        try file.close()
        let target = files.root.appendingPathComponent("target")
        try files.write(message("symlink"), to: target)
        try FileManager.default.createSymbolicLink(at: files.session.deletingLastPathComponent().appendingPathComponent("session.v7.jsonl"), withDestinationURL: target)
        #expect(files.reader().scan(tools: ["dsh"]).count == 1)
    }
}

// Real frames produced once by Zstandard CLI 1.5.7 from synthetic JSONL.
// Levels 1, 3 (streaming, --no-check), 9 (four streams), 19 (multiple blocks).
// Tests and shipped code do not require or execute the CLI.
private enum Frame {
    static let fast = Data(base64Encoded: """
        KLUv/STTpQQA0gkfHGCpc4RVidhMQ4uNLZvCqSFIITasaCsORABYECKAGCPSz30h260yGAbTJezTaPN15HlayBX6UVM7zPcV4x/W
        yCmgXaZ22fPRMic11XP89aPY6jWiOc+zdpiHeW1lX0qSCJRlURhkwBz5lVp/fQ/KvFKgJ21uzPr8Uok+DAcAX/Gik+icGXNTjhSf
        y2cbql61B/zSvOw=
        """, options: .ignoreUnknownCharacters)!
    static let stream = Data(base64Encoded: """
        KLUv/QBYvQQA8skfHmC1zgEEVt1iMw0t0tGyKbADKlguNmjXrzgQAWBI5IIY42H0c1fHdpsAisJguoZtFl2uVp6jddyhnxS1w3xX
        Mb5hfRjC2WVplz3/LHO7TM/x1Rex02uBxjzP2mEe5rWVXSFrEZAkQZSjoBj5hVpffQOUeaFBR9rcmPX5lQb6MAcAX5mik+iceXBD
        7hTfMKmGVb1qDw==
        """, options: .ignoreUnknownCharacters)!
    static let dense = Data(base64Encoded: """
        KLUv/WRpEc0JAIaQMh5gh9sIio2DkY16e0WJGwDVS7aIKDMzMy924jA1MQwqAC8AKACXLlGuka6RTjWV3LGqvN3riRzTvUJpd9wT
        KMZeAdAW1ZjCmLp0vzho1wgBjzAowx0oHVu+YAk0ZrEwdzTNIZhKHAoF/2zxn1y6xCdLYWAwi91xqPAMphkoh6qamZmZmYmIiIiI
        6HjzaiKSrq0EQxZrLYSmaRIbs+7IbwpjAEEwUR+EhhFCCKFzzjnnnHPc3d3d3bu7u7u7mZmZmZl3d3d3d1VVVTVpqCHgQZLUr9ag
        oyQdEkAgCCAoDAFC8AjB/+Mf///3/3f//////f9//3//////7///+//b/3l2xt6vY+u9Oqfep7P0ekcHC3RVam0/jNYcNUCYJP5k
        JZj025Xqz/v5Dcp95kdoRTX/81clt1UFgZoh
        """, options: .ignoreUnknownCharacters)!
    static let multi = Data(base64Encoded: """
        KLUv/aQFAAQAxAAAgDAxMjM0NTY3ODlBQkNERQoBANr/J59LRAAAAAEA/f+TTyApAABsYXN0CodIF7Q=
        """, options: .ignoreUnknownCharacters)!
    static let codex = Data(base64Encoded: """
        KLUv/QBYpQQAwokeHHAl1gEkWNepu0QztVXhdgalKvRFf5ObB6BBjwnCnHMaHd3NOQjhAJXUzWHsYcfXOEkwIiW168u9A2jr5t2i
        U6ixgOsEMtSNB9h8UOiqbqECJYZDB+Po+f6x1JDZ6kthzhOD+h5Zl3skOWVJ7+apmaHmFoQMv+e39GUIADY5g6dUOEgIr2l+sM+Y
        AQnlTdWLzQ==
        """, options: .ignoreUnknownCharacters)!

    static func raw(_ bytes: Data) -> Data {
        let block = bytes.count * 8 + 1
        return Data([40, 181, 47, 253, 32, UInt8(bytes.count), UInt8(block & 255), UInt8(block >> 8), 0]) + bytes
    }

    static func decode(_ bytes: Data) throws -> Data {
        var input = bytes, out = Data()
        try AIUsageLogZstd.frame(read: { n in
            let data = input.prefix(n)
            input.removeFirst(data.count)
            return Array(data)
        }, emit: { out.append(contentsOf: $0) })
        return out
    }
}

@Suite("AIUsageLog: zstd frames")
struct AIUsageLogZstdTests {
    @Test func concatenatedFramesAndTornTail() throws {
        let files = Logs(), path = files.session.appendingPathExtension("zstd")
        try files.write(Frame.fast + Frame.stream + Frame.dense.dropLast(3), to: path)
        let reader = files.reader()
        let events = reader.scan(tools: ["dsh"])
        #expect(events.map(\.input) == [3, 5])
        #expect(reader.scan(tools: ["dsh"]).isEmpty)
        reader.commit()
        #expect(files.reader().scan(tools: ["dsh"]).count == 2) // Not yet complete: never checkpointed.
        try files.append(Frame.dense.suffix(3), to: path)
        let delta = reader.scan(tools: ["dsh"])
        #expect(delta.map(\.input) == [11])
        reader.commit()
        #expect(files.reader().scan(tools: ["dsh"]).isEmpty)
    }

    @Test func codexCompressionAndArchiveKeepID() throws {
        let files = Logs(), compressed = files.rollout.appendingPathExtension("zst")
        try files.write(Frame.codex, to: compressed)
        let reader = files.reader(), first = reader.scan(tools: ["codex"])
        #expect(first.map(\.input) == [45])
        try files.write(Frame.decode(Frame.codex), to: files.rollout)
        #expect(reader.scan(tools: ["codex"]).isEmpty)
        try FileManager.default.removeItem(at: compressed)
        let archived = files.codex.appendingPathComponent("archived_sessions/rollout-moved.jsonl")
        try files.write(Frame.decode(Frame.codex), to: archived)
        #expect(reader.scan(tools: ["codex"]).isEmpty)
        #expect(files.reader().scan(tools: ["codex"]).map(\.id) == first.map(\.id))
    }

    @Test func restoredCompressedParent() throws {
        let files = Logs(), compressed = files.rollout.appendingPathExtension("zst")
        try files.write(Frame.codex, to: compressed)
        let reader = files.reader()
        #expect(reader.scan(tools: ["codex"]).count == 1)
        reader.commit()
        let child = #"{"type":"session_meta","timestamp":"2026-07-10T03:00:04Z","payload":{"id":"new","forked_from_id":"c-1"}}"# + "\n"
        let replay = count(5, total: usage(67, 22, 6)) + count(6, total: usage(87, 30, 9))
        try files.write(child + replay, to: files.rollout.deletingLastPathComponent().appendingPathComponent("rollout-b.jsonl"))
        #expect(files.reader().scan(tools: ["codex"]).map(\.input) == [12])
    }

    @Test func splitAcrossFramesAndRunLength() throws {
        let files = Logs(), path = files.session.appendingPathExtension("zstd")
        let line = Data(message("split").utf8)
        try files.write(Frame.raw(line.prefix(100)), to: path)
        let reader = files.reader()
        #expect(reader.scan(tools: ["dsh"]).isEmpty)
        reader.commit()
        try files.append(Frame.raw(line.dropFirst(100)), to: path)
        #expect(reader.scan(tools: ["dsh"]).map(\.input) == [11])
        let run = Data([40, 181, 47, 253, 32, 32, 3, 1, 0, 65])
        #expect(try Frame.decode(run) == Data(repeating: 65, count: 32))
    }

    @Test func multiBlockAndTruncation() throws {
        let expected = Data((String(repeating: "0123456789ABCDE\n", count: 16384) + "last\n").utf8)
        #expect(try Frame.decode(Frame.multi) == expected)
        for prefix in 0..<Frame.fast.count {
            #expect(throws: (any Error).self) { try Frame.decode(Frame.fast.prefix(prefix)) }
        }
        // Reserved block, impossible window, bogus dictionary and bad checksum.
        for frame in [Data([40,181,47,253,32,1,7,0,0]), Data([40,181,47,253,0,255]),
                      Data([40,181,47,253,33,1,0]), Frame.multi.dropLast() + [0]] {
            #expect(throws: (any Error).self) { try Frame.decode(frame) }
        }
    }

    @Test func badChecksumRollsBackOnlyBadFrame() throws {
        let files = Logs(), path = files.session.appendingPathExtension("zstd")
        var broken = Frame.dense
        broken[broken.count - 1] ^= 1
        try files.write(Frame.fast + broken, to: path)
        let reader = files.reader()
        #expect(reader.scan(tools: ["dsh"]).map(\.input) == [3])
        reader.commit()
        try files.write(Frame.fast + Frame.dense, to: path)
        #expect(reader.scan(tools: ["dsh"]).map(\.input) == [11])
    }
}
