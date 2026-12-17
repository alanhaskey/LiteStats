import CryptoKit
import Darwin
import Foundation

/// Synchronous; use a background queue. Only commit() persists stamps; no session text or paths.
public final class AIUsageLogReader: @unchecked Sendable {
    private let codexHome: URL, dshHome: URL
    private let lock = NSLock()
    private var cursors = [URL: Cursor]()
    private var seen = Set<String>()

    private let cacheFile: URL?
    private var saved = [String: Checkpoint]()
    private var scanned = Set<String>()
    private var cancelled = false

    public convenience init() { self.init(cacheDirectory: nil) }

    /// Use a directory with the same lifetime as the event store. Remove the
    /// stamp file too when the store is cleared, or use a fresh directory.
    public convenience init(cacheDirectory: URL?) {
        self.init(codexHome: Self.home("CODEX_HOME", ".codex"), dshHome: Self.home("DSH_HOME", ".dsh"), cacheDirectory: cacheDirectory)
    }

    private static func home(_ variable: String, _ folder: String) -> URL {
        if let value = getenv(variable), value.pointee != 0 {
            return URL(fileURLWithPath: String(cString: value), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(folder)
    }

    public static func sessionDirectories(tools: Set<String>) -> [URL] {
        var dirs = [URL]()
        if tools.contains("codex") {
            let root = home("CODEX_HOME", ".codex")
            dirs += [root.appending(path: "sessions"), root.appending(path: "archived_sessions")]
        }
        if tools.contains("dsh") { dirs.append(home("DSH_HOME", ".dsh").appending(path: "sessions")) }
        return dirs
    }

    init(codexHome: URL, dshHome: URL, cacheDirectory: URL? = nil) {
        self.codexHome = codexHome
        self.dshHome = dshHome
        cacheFile = cacheDirectory?.appendingPathComponent("ai-usage-stamps-v1.json")
        if let cacheFile, let data = try? Data(contentsOf: cacheFile),
           let entries = try? JSONDecoder().decode([String: Checkpoint].self, from: data) {
            saved = entries
        }
    }

    /// Call only after *all* returned events are durable. A failed cache write
    /// costs another scan, never a lost event. Discard this reader on DB failure.
    public func commit() {
        lock.lock()
        defer { lock.unlock() }
        guard let cacheFile, !cancelled, !Task.isCancelled, !scanned.isEmpty else { return }
        var entries = saved.filter { !scanned.contains($0.value.tool) }
        for cursor in cursors.values where scanned.contains(cursor.tool) {
            if let entry = cursor.checkpoint { entries[cursor.key] = entry }
        }
        guard entries != saved else { return }
        do {
            try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: cacheFile, options: .atomic)
            saved = entries
        } catch { return }
    }

    public func scan(tools: Set<String>) -> [AIUsageEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return [] }
        defer { if Task.isCancelled { cancelled = true } }
        var result = [AIUsageEvent]()
        func accept(_ event: AIUsageEvent) {
            if seen.insert(event.id).inserted { result.append(event) }
        }
        for tool in ["codex", "dsh"] where tools.contains(tool) {
            if Task.isCancelled { return [] }
            scanned.insert(tool)
            var files = [URL]()
            if tool == "codex" {
                collect(codexHome.appendingPathComponent("sessions"), depth: 3, dsh: false, into: &files)
                collect(codexHome.appendingPathComponent("archived_sessions"), depth: 0, dsh: false, into: &files)
            } else {
                collect(dshHome.appendingPathComponent("sessions"), depth: 2, dsh: true, into: &files)
            }
            let paths = Set(files)
            cursors = cursors.filter { $0.value.tool != tool || paths.contains($0.key) }
            var parents = [String: Cursor](), forks = [Cursor]()
            for url in files.sorted(by: { $0.path < $1.path }) {
                if Task.isCancelled { return [] }
                if tool == "codex", url.pathExtension == "zst", paths.contains(url.deletingPathExtension()) { continue }
                let cursor = cursors[url] ?? Cursor(tool: tool, file: url)
                cursors[url] = cursor
                cursor.refresh(saved: saved[cursor.key])
                if tool == "codex" { parents[cursor.sessionKey] = cursor }
                if cursor.parser.parent != nil, !cursor.pending.isEmpty {
                    forks.append(cursor)
                } else {
                    cursor.drain(parent: nil, accept: accept)
                }
            }
            // Resolve after every file has advanced: enumeration order must not
            // decide whether an archived parent's replay gets counted twice.
            for cursor in forks {
                if Task.isCancelled { return [] }
                guard let id = cursor.parser.parent, let parent = parents[digest(id)], parent !== cursor,
                      parent.loadTimeline() else { continue }
                cursor.drain(parent: parent, accept: accept)
            }
        }
        return Task.isCancelled ? [] : result
    }

    private func collect(_ dir: URL, depth: Int, dsh: Bool, into files: inout [URL]) {
        var info = stat()
        guard lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names {
            if Task.isCancelled { return }
            let url = dir.appendingPathComponent(name, isDirectory: false)
            if (!dsh || depth == 0), name.hasPrefix(dsh ? "session." : "rollout-"),
               name.hasSuffix(".jsonl") || name.hasSuffix(dsh ? ".jsonl.zstd" : ".jsonl.zst") {
                files.append(url)
            } else if depth > 0 {
                collect(url, depth: depth - 1, dsh: dsh, into: &files)
            }
        }
    }
}

private func digest(_ string: String) -> String {
    Data(SHA256.hash(data: Data(string.utf8)).prefix(16)).base64EncodedString()
}

private struct Checkpoint: Codable, Equatable {
    let tool: String, sessionKey: String, stamp: Stamp
}

private struct Stamp: Codable, Equatable {
    let device: dev_t, inode: ino_t, size: Int64
    let modified: Int, changed: Int
    init(_ s: stat) {
        device = s.st_dev
        inode = s.st_ino
        size = s.st_size
        modified = s.st_mtimespec.tv_sec &* 1_000_000_000 &+ s.st_mtimespec.tv_nsec
        changed = s.st_ctimespec.tv_sec &* 1_000_000_000 &+ s.st_ctimespec.tv_nsec
    }
}

private final class Cursor {
    let tool: String
    let fallbackID: String, key: String, fileURL: URL
    private var restored: Checkpoint?
    var sessionKey: String { restored?.sessionKey ?? digest(parser.session) }
    var checkpoint: Checkpoint? {
        if let restored { return restored }
        guard let stamp, offset == stamp.size, pending.isEmpty else { return nil }
        return Checkpoint(tool: tool, sessionKey: tool == "codex" ? sessionKey : "", stamp: stamp)
    }
    var parser: AIUsageLogParser
    var pending = [AIUsageLogRecord]()
    private var timeline = [(date: Date, signature: Int)]()
    private var parentIndex = 0
    private var stamp: Stamp?
    private var offset: Int64 = 0
    private var anchor: SHA256.Digest?

    init(tool: String, file: URL) {
        self.tool = tool
        fileURL = file
        key = digest(tool + ":" + file.path)
        fallbackID = String(file.lastPathComponent.split(separator: ".").first ?? "")
        parser = AIUsageLogParser(session: fallbackID)
    }

    // Compare only the leading subsequence, not arbitrary equal-size calls.
    // Even skipped snapshots must advance the child's cumulative baseline.
    func drain(parent: Cursor?, accept: (AIUsageEvent) -> Void) {
        for record in pending {
            if Task.isCancelled { return }
            if let parent, parser.parent != nil, let point = record.point {
                let cutoff = parser.forkTime ?? point.date
                let history = parent.timeline
                if parentIndex <= history.count, let i = history[parentIndex...].firstIndex(where: {
                    $0.date <= cutoff && $0.signature == point.signature
                }) {
                    parentIndex = i + 1
                    continue
                }
                parser.parent = nil
            }
            if let event = record.event { accept(event) }
        }
        pending.removeAll()
    }

    // Restored parents need no parsing until a changed fork actually refers
    // to them. Do not suppress new events if the file changed during the scan.
    func loadTimeline() -> Bool {
        if let restored {
            let replay = Cursor(tool: tool, file: fileURL)
            replay.refresh(saved: nil)
            guard replay.stamp == restored.stamp, replay.offset == restored.stamp.size,
                  replay.sessionKey == restored.sessionKey else { return false }
            timeline = replay.timeline
            parser = replay.parser
            offset = replay.offset
            anchor = replay.anchor
            self.restored = nil
        }
        return stamp != nil && offset == stamp?.size
    }

    func refresh(saved: Checkpoint?) {
        let url = fileURL
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Stamp(info) != stamp else { return }
        if stamp == nil, let saved, saved.tool == tool, saved.stamp == Stamp(info) {
            stamp = saved.stamp
            restored = saved
            return
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        let current = Stamp(info)
        // Compare a short boundary fingerprint as well as inode: a truncate +
        // rewrite can grow beyond the old EOF between two polls.
        func fingerprint() throws -> SHA256.Digest? {
            guard offset > 0 else { return nil }
            let n = min(256, Int(offset))
            try file.seek(toOffset: UInt64(offset) - UInt64(n))
            guard let data = try file.read(upToCount: n), data.count == n else { throw ReadError.short }
            return SHA256.hash(data: data)
        }
        do {
            let grew = stamp?.device == current.device && stamp?.inode == current.inode && current.size > (stamp?.size ?? 0)
            if try restored != nil || offset == 0 || !grew || fingerprint() != anchor {
                restored = nil
                offset = 0
                parser = AIUsageLogParser(session: fallbackID)
                pending.removeAll()
                timeline.removeAll()
                parentIndex = 0
            }
            try file.seek(toOffset: UInt64(offset))
            let input = LogInput(file: file, position: offset, end: current.size)
            let compressed = url.pathExtension != "jsonl"
            var lines = LogLines()
            while input.position < current.size {
                if Task.isCancelled { return }
                var next = parser
                let start = pending.count
                func consume(_ bytes: ArraySlice<UInt8>) {
                    lines.feed(bytes) { line in
                        if let record = next.parse(line, dsh: tool == "dsh"), record.point != nil || record.event != nil {
                            pending.append(record)
                        }
                    }
                }
                if compressed {
                    do {
                        try AIUsageLogZstd.frame(read: input.read, emit: consume)
                    } catch {
                        // A frame may have produced several blocks before a torn
                        // tail or bad checksum. Discard all its metadata atomically.
                        pending.removeSubrange(start...)
                        if case ReadError.incomplete = error { break }
                        if error is AIUsageLogZstd.Failure { break }
                        throw error
                    }
                } else {
                    let n = min(65536, Int(current.size - input.position))
                    consume(try input.read(n)[...])
                }
                if lines.trailing > 0, compressed || (tool == "codex" && input.position == current.size),
                   let record = next.parse(lines.buffer, dsh: tool == "dsh") {
                    pending.append(record)
                    lines = LogLines()
                }
                parser = next
                if tool == "codex" {
                    for record in pending[start...] {
                        if let point = record.point { timeline.append(point) }
                    }
                }
                offset = input.position - (compressed ? 0 : lines.trailing)
            }
            // A producer may split JSON across two independent frames. Never
            // persist a partial line or its text. Replay this exceptional case
            // from the start only when the compressed file grows again.
            if compressed, lines.trailing > 0 { offset = 0 }
            anchor = try fingerprint()
            stamp = current
        } catch {
            // A concurrent replacement or short read will be retried next scan.
            stamp = nil
        }
    }
}

private enum ReadError: Error { case short, incomplete }

// File reads are bounded by the stat snapshot. Small fields in a zstd stream
// must not issue one system call per field.
private final class LogInput {
    let file: FileHandle, end: Int64
    var position: Int64
    private var bytes = ArraySlice<UInt8>()
    init(file: FileHandle, position: Int64, end: Int64) {
        self.file = file
        self.position = position
        self.end = end
    }
    func read(_ n: Int) throws -> [UInt8] {
        if Task.isCancelled { throw CancellationError() }
        guard n <= end - position else { throw ReadError.incomplete }
        if bytes.count < n {
            let size = min(max(65536, n - bytes.count), Int(end - position) - bytes.count)
            guard let data = try file.read(upToCount: size), data.count == size else { throw ReadError.short }
            bytes = (Array(bytes) + data)[...]
        }
        defer { position += Int64(n); bytes.removeFirst(n) }
        return Array(bytes.prefix(n))
    }
}

private struct LogLines {
    var buffer = Data()
    var trailing: Int64 = 0
    mutating func feed(_ bytes: ArraySlice<UInt8>, consume: (Data) -> Void) {
        var rest = bytes
        while !rest.isEmpty {
            if Task.isCancelled { return }
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            trailing += Int64(end - rest.startIndex)
            // Skip oversized tool output through LF, never parse its suffix as a record.
            if trailing <= 8 << 20 { buffer.append(contentsOf: rest[..<end]) }
            else { buffer.removeAll() }
            guard end < rest.endIndex else { return }
            if !buffer.isEmpty { consume(buffer) }
            buffer.removeAll(keepingCapacity: buffer.count < 65536)
            trailing = 0
            rest = rest[(end + 1)...]
        }
    }
}
