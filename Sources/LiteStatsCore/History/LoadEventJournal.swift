import Foundation

/// 与 HistoryStore 共用锁和串行 I/O 队列。只原子替换变化的事件，不反复编码整本历史。
struct LoadEventJournal {
    static let limit = 64
    static let lifetime: TimeInterval = 30 * 86400
    private let directory: URL
    private let queue: DispatchQueue
    private var finished: [LoadEvent] = []
    var detector = LoadEventDetector()

    init(directory: URL, queue: DispatchQueue) {
        self.directory = directory
        self.queue = queue
        for url in Self.files(in: directory) {
            guard let data = try? Data(contentsOf: url),
                  var event = try? PropertyListDecoder().decode(LoadEvent.self, from: data),
                  event.id.uuidString == url.deletingPathExtension().lastPathComponent,
                  event.start <= event.end, !event.signals.isEmpty, !event.points.isEmpty else { continue }
            // 非正常退出留下的检查点不能在重启后接着算，也不能声称已经恢复。
            if event.status == .recording { event.status = .interrupted }
            finished.append(event)
        }
        finished.sort { $0.end > $1.end }
        prune(now: Date())
    }

    static func files(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "lsevent" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
    }

    func events(in interval: DateInterval) -> [LoadEvent] {
        var result = finished.filter { $0.overlaps(interval) }
        if let event = detector.active, event.overlaps(interval) { result.insert(event, at: 0) }
        return result
    }

    mutating func save(_ event: LoadEvent) {
        let url = directory.appendingPathComponent(event.id.uuidString + ".lsevent")
        queue.async {
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(event).write(to: url, options: .atomic)
            } catch { NSLog("LiteStats: event write failed: %@", error.localizedDescription) }
        }
        if event.status != .recording {
            finished.insert(event, at: 0)
            finished.sort { $0.end > $1.end }
        }
        prune(now: event.end)
    }

    mutating func prune(now: Date) {
        let capacity = Self.limit - (detector.active == nil ? 0 : 1)
        while let last = finished.last, finished.count > capacity || now.timeIntervalSince(last.end) > Self.lifetime {
            let url = directory.appendingPathComponent(last.id.uuidString + ".lsevent")
            finished.removeLast()
            queue.async { try? FileManager.default.removeItem(at: url) }
        }
    }

    mutating func clear() {
        detector = LoadEventDetector()
        finished.removeAll()
    }
}
