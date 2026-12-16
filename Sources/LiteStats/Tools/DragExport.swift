import Foundation
import LiteStatsCore

/// 暂存副本直接拖出。剪贴板文件和旧版仅有书签的记录仍在拖出时按需克隆。
struct DragExport {
    let urls: [URL]
    private static let cache = ShelfCache(store: FileManager.default.temporaryDirectory.appendingPathComponent("dev.litestats.exports"))
    private let ephemeral: [UUID]

    init(files: [ShelfFile]) throws {
        var created: [UUID] = []
        do {
            urls = try files.map { file in
                if let cached = file.snapshot { return cached.standardizedFileURL }
                guard let source = file.originalURL(), FileManager.default.isReadableFile(atPath: source.path) else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                // 剪贴板、旧书签或已被系统清理的副本：拖动中只尝试快速克隆，不阻塞鼠标。
                let id = UUID()
                if let snapshot = try? Self.cache.snapshot(source, id: id, cloneOnly: true) {
                    created.append(id)
                    return snapshot
                }
                return source.standardizedFileURL
            }
            ephemeral = created
        } catch {
            for id in created { Self.cache.discard(id) }
            throw error
        }
    }

    func finish(accepted: Bool) {
        for id in ephemeral {
            if accepted { Self.cache.retire(id) } else { Self.cache.discard(id) }
        }
    }

    static func removeExpired() { cache.cleanOrphans(keeping: []) }
}
