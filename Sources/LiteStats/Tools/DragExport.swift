import Foundation
import Darwin
import LiteStatsCore

/// 一次拖出一份不可变清单。临时文件在接收方异步读取期间保持原路径。
struct DragExport: Sendable {
    let urls: [URL]
    private static let cache = ShelfCache(store: FileManager.default.temporaryDirectory.appendingPathComponent("dev.litestats.exports"))
    private let ephemeral: UUID?

    init(files: [ShelfFile], archive: Bool = false) throws {
        guard !files.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
        let sources = try files.map { file -> URL in
            guard let url = file.resolve(), FileManager.default.isReadableFile(atPath: url.path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return url.standardizedFileURL
        }
        if archive || files.count > 1 {
            let id = UUID()
            do {
                let folder = try Self.cache.createFolder(id)
                let batch = try Self.prepare(sources, in: folder, archive: archive)
                urls = archive ? [try Self.zip(batch, in: folder)] : batch
                ephemeral = id
            } catch {
                Self.cache.discard(id)
                throw error
            }
        } else {
            let id = UUID()
            if !files[0].hasSnapshot, let snapshot = try? Self.cache.snapshot(sources[0], id: id, cloneOnly: true) {
                urls = [snapshot]; ephemeral = id
            } else {
                urls = sources; ephemeral = nil
            }
        }
    }

    // 不给接收方混合传递来自下载目录、聊天容器的路径。普通批量拖动只做快速克隆，
    // 跨卷和目录保留原引用；归档在后台进行，允许真正复制，绝不静默跳过失败项。
    private static func prepare(_ sources: [URL], in folder: URL, archive: Bool) throws -> [URL] {
        let fm = FileManager.default
        let stage = folder.appendingPathComponent("items", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        var names = Set<String>()
        return try sources.map { source in
            try Task.checkCancellation()
            let base = source.lastPathComponent
            guard !base.isEmpty, !["/", ".", ".."].contains(base) else { throw CocoaError(.fileReadInvalidFileName) }
            var name = base
            var suffix = 2
            while !names.insert(name.lowercased()).inserted {
                let ext = source.pathExtension
                name = source.deletingPathExtension().lastPathComponent + " (\(suffix))" + (ext.isEmpty ? "" : "." + ext)
                suffix += 1
            }
            let target = stage.appendingPathComponent(name)
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            if info.isRegularFile == true, info.isSymbolicLink != true,
               clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 { return target }
            if !archive {
                guard name == base else { throw CocoaError(.fileWriteFileExists) }
                return source
            }
            guard info.isSymbolicLink != true, info.isRegularFile == true || info.isDirectory == true,
                  !stage.resolvingSymlinksInPath().path.hasPrefix(source.resolvingSymlinksInPath().path + "/") else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            try fm.copyItem(at: source, to: target)
            return target
        }
    }

    private static func zip(_ batch: [URL], in folder: URL) throws -> URL {
        let stage = folder.appendingPathComponent("items", isDirectory: true)
        let name = batch.count == 1 ? batch[0].lastPathComponent : "LiteStats-\(batch.count)"
        let output = folder.appendingPathComponent(name + ".zip")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        task.currentDirectoryURL = stage
        task.environment = ["LC_ALL": "en_US.UTF-8"]
        // 只枚举隔离目录，避免把以 @、- 等开头的用户文件名当作 tar 参数或其他归档。
        task.arguments = ["--format", "zip", "--options", "zip:compression-level=1", "--no-mac-metadata",
                          "--no-xattrs", "-cf", output.path, "-s", #",^\./,,"#, "--", "."]
        task.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        try task.run()
        while done.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if Task.isCancelled, task.isRunning { task.terminate() }
        }
        try Task.checkCancellation()
        guard task.terminationStatus == 0, FileManager.default.isReadableFile(atPath: output.path) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.removeItem(at: stage)
        return output
    }

    func matches(_ actual: [URL]) -> Bool {
        func paths(_ list: [URL]) -> [String] { list.map { $0.standardizedFileURL.path }.sorted() }
        return paths(urls) == paths(actual)
    }

    func finish(accepted: Bool) {
        if let id = ephemeral {
            if accepted { Self.cache.retire(id) } else { Self.cache.discard(id) }
        }
    }

    static func removeExpired() { cache.cleanOrphans(keeping: []) }
}
