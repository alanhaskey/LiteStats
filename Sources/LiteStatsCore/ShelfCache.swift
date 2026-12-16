import CryptoKit
import Darwin
import Foundation

/// 只有来源不稳定的单文件需要落地。每个工作区、每条记录都有独立目录，文件名保持原样。
package struct ShelfCache: Sendable {
    private let base: URL
    private var fm: FileManager { .default }

    package init(store: URL) {
        // 使用用户专属临时区，避免共用 /tmp 下的固定可写目录。
        let key = SHA256.hash(data: Data(store.standardizedFileURL.path.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        base = FileManager.default.temporaryDirectory.appendingPathComponent(".litestats/\(key)", isDirectory: true)
    }

    package static func isTransient(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return ["Library/Containers/", "Library/Group Containers/"].contains { path.hasPrefix(NSHomeDirectory() + "/" + $0) }
            || path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/")
            || path.hasPrefix("/tmp/")
    }

    private func folder(_ id: UUID) -> URL { base.appendingPathComponent(id.uuidString, isDirectory: true) }

    package func createFolder(_ id: UUID) throws -> URL {
        let url = folder(id)
        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    package func snapshot(_ url: URL, id: UUID, cloneOnly: Bool = false) throws -> URL? {
        guard Self.isTransient(url) else { return nil }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        let parent = folder(id)
        let destination = parent.appendingPathComponent(url.lastPathComponent)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            // 同卷 APFS 优先写时复制。跨卷等不支持克隆的情况必须在拖放结束前取得独立副本。
            if clonefile(url.path, destination.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                if cloneOnly { discard(id); return nil }
                try fm.copyItem(at: url, to: destination)
            }
            guard fm.isReadableFile(atPath: destination.path) else { throw CocoaError(.fileReadNoPermission) }
            return destination
        } catch {
            discard(id)
            throw error
        }
    }

    package func discard(_ id: UUID) { try? fm.removeItem(at: folder(id)) }

    package func retire(_ id: UUID) {
        // 目标可能在松手后才异步读取。目录不改名，给接收程序一小时读取窗口。
        let url = folder(id)
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3600) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    package func cleanOrphans(keeping live: Set<UUID>) {
        let entries = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.contentModificationDateKey])
        for entry in entries ?? [] {
            guard let id = UUID(uuidString: entry.lastPathComponent), !live.contains(id),
                  let stamp = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  stamp.timeIntervalSinceNow < -3600 else { continue }
            discard(id)
        }
    }
}
