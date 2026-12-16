import Foundation
import CryptoKit

/// 普通应用书签（非沙盒）；书签失效时不能悄悄把同一路径的新文件当成原文件。
public struct ShelfFile: Identifiable, Codable, Sendable {
    public let id: UUID
    public let path: String
    fileprivate let bookmark: Data
    // 老索引没有此字段。原书签始终保留，系统回收临时目录时仍可回退。
    fileprivate var stagedURL: URL?
    package var hasSnapshot: Bool { stagedURL != nil }
    package var snapshot: URL? {
        guard let stagedURL, FileManager.default.isReadableFile(atPath: stagedURL.path) else { return nil }
        return stagedURL
    }
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }

    public init(_ url: URL) throws {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        id = UUID()
        path = url.standardizedFileURL.path
        bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public func resolve() -> URL? {
        snapshot ?? originalURL()
    }

    package func originalURL() -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

public struct ClipRecord: Identifiable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, code, link, image, files }
    public let id: UUID
    public let kind: Kind
    public let preview: String
    public let files: [ShelfFile]
    public let imageType: String?
    public let size: Int
    fileprivate let fingerprint: Data
    public fileprivate(set) var favorite: Bool
    public fileprivate(set) var date: Date

    public static func classify(_ text: String) -> Kind {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: \.isWhitespace), let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil { return .link }
        let markers = ["func ","class ","def ","let ","const ","import ","#!/", "function ","var ","public ","struct ","#include ","SELECT ","```", "<html"]
        if markers.contains(where: trimmed.hasPrefix) || (trimmed.contains("\n") && (trimmed.contains("{") || trimmed.contains("=>"))) { return .code }
        return .text
    }
}

/// 索引与正文分开，图片不进常驻对象；操作只提交新索引，失败不移除旧引用。
public final class WorkspaceStore {
    public enum Failure: Error { case tooLarge, full, invalid }
    public static let maxText = 1_048_576
    public static let maxImage = 24 * 1_048_576
    public static let maxBytes = 128 * 1_048_576
    private let root: URL
    private let shelfCache: ShelfCache
    public private(set) var files: [ShelfFile]
    public private(set) var clips: [ClipRecord]

    public init(directory: URL) throws {
        root = directory
        shelfCache = ShelfCache(store: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        func load<T: Decodable>(_ name: String) throws -> [T] {
            let file = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { return [] }
            return try PropertyListDecoder().decode([T].self, from: Data(contentsOf: file))
        }
        files = try load("shelf.plist")
        clips = try load("clips.plist")
        shelfCache.cleanOrphans(keeping: Set(files.map(\.id)))
        // 回收崩溃时尚未提交索引的正文，只碰本模块自己命名的文件。
        let known = Set(clips.map(\.id))
        for url in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "clip" {
            if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent), !known.contains(id) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func save<T: Encodable>(_ records: [T], to name: String) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(records).write(to: root.appendingPathComponent(name), options: .atomic)
    }

    public func stage(_ urls: [URL]) throws { try stage(urls, protectTransient: true) }

    package func stage(_ urls: [URL], protectTransient: Bool) throws {
        guard !urls.isEmpty else { throw Failure.invalid }
        var seen = Set(files.compactMap { $0.originalURL()?.standardizedFileURL.path })
        var incoming: [ShelfFile] = []
        do {
            for url in urls {
                var file = try ShelfFile(url)
                guard seen.insert(file.path).inserted else { continue }
                if protectTransient { file.stagedURL = try shelfCache.snapshot(url, id: file.id) }
                incoming.append(file)
            }
            guard !incoming.isEmpty else { return }
            let updated = files + incoming
            try save(updated, to: "shelf.plist")
            files = updated
        } catch {
            for file in incoming where file.hasSnapshot { shelfCache.discard(file.id) }
            throw error
        }
    }

    public func removeFiles(_ ids: Set<UUID>) throws { try removeFiles(ids, exported: false) }

    private func removeFiles(_ ids: Set<UUID>, exported: Bool) throws {
        let removed = files.filter { ids.contains($0.id) && $0.hasSnapshot }
        let updated = files.filter { !ids.contains($0.id) }
        try save(updated, to: "shelf.plist")
        files = updated
        for file in removed {
            if exported { shelfCache.retire(file.id) } else { shelfCache.discard(file.id) }
        }
    }

    public func finishDrag(_ ids: Set<UUID>, accepted: Bool) throws {
        guard accepted else { return }
        try removeFiles(ids, exported: true)
    }

    private func payload(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".clip") }
    package func imageURL(_ record: ClipRecord) -> URL? {
        record.kind == .image ? payload(record.id) : nil
    }
    public func content(_ record: ClipRecord) throws -> Data {
        try Data(contentsOf: payload(record.id), options: .mappedIfSafe)
    }

    public func addText(_ text: String) throws {
        guard !text.isEmpty else { throw Failure.invalid }
        guard text.utf8.count <= Self.maxText else { throw Failure.tooLarge }
        try add(kind: ClipRecord.classify(text), preview: String(text.prefix(300)), data: Data(text.utf8))
    }

    public func addImage(_ data: Data, type: String) throws {
        guard !data.isEmpty, data.count <= Self.maxImage else { throw Failure.tooLarge }
        try add(kind: .image, preview: "", data: data, imageType: type)
    }

    public func addFiles(_ urls: [URL]) throws {
        guard urls.count <= 256 else { throw Failure.tooLarge }
        let refs = try urls.map(ShelfFile.init)
        guard !refs.isEmpty else { throw Failure.invalid }
        try add(kind: .files, preview: String(refs.map(\.name).joined(separator: ", ").prefix(300)),
                data: Data(refs.map(\.path).joined(separator: "\0").utf8), files: refs)
    }

    private func add(kind: ClipRecord.Kind, preview: String, data: Data, files: [ShelfFile] = [], imageType: String? = nil) throws {
        let digest = Data(SHA256.hash(data: data))
        let old = clips.first { $0.kind == kind && $0.fingerprint == digest }
        let item = ClipRecord(id: old?.id ?? UUID(), kind: kind, preview: preview, files: files,
                              imageType: imageType, size: data.count + files.reduce(0) { $0 + $1.bookmark.count }, fingerprint: digest,
                              favorite: old?.favorite ?? false, date: Date())
        let next = try trimmed([item] + clips.filter { $0.id != item.id })
        guard next.contains(where: { $0.id == item.id }) else { throw Failure.full }
        if kind != .files { try data.write(to: payload(item.id), options: .atomic) }
        do { try commit(next) } catch {
            if old == nil && !clips.contains(where: { $0.id == item.id }) { try? FileManager.default.removeItem(at: payload(item.id)) }
            throw error
        }
    }

    private func trimmed(_ list: [ClipRecord]) throws -> [ClipRecord] {
        var budget = Self.maxBytes - list.filter(\.favorite).reduce(0) { $0 + $1.size }
        guard budget >= 0 else { throw Failure.full }
        var count = 0
        return list.filter { record in
            if record.favorite { return true }
            guard count < 100, record.size <= budget else { return false }
            count += 1
            budget -= record.size
            return true
        }
    }

    private func commit(_ next: [ClipRecord]) throws {
        try save(next, to: "clips.plist")
        let keep = Set(next.map(\.id))
        let removed = clips.filter { $0.kind != .files && !keep.contains($0.id) }
        clips = next
        for item in removed {
            let url = payload(item.id)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    public func toggleFavorite(_ id: UUID) throws {
        var next = clips
        guard let index = next.firstIndex(where: { $0.id == id }) else { return }
        next[index].favorite.toggle()
        if !next[index].favorite { next.insert(next.remove(at: index), at: 0) }
        try commit(trimmed(next))
    }
    public func removeClip(_ id: UUID) throws { try commit(clips.filter { $0.id != id }) }
    public func clearClips(keepFavorites: Bool) throws { try commit(clips.filter { keepFavorites && $0.favorite }) }
}
