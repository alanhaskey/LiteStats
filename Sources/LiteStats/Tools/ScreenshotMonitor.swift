import CoreServices
import Foundation
import UniformTypeIdentifiers

/// 只关心系统截图目录中新落盘的图片。既不监听按键，也不枚举桌面或读取屏幕。
@MainActor
final class ScreenshotMonitor {
    static var saveDirectory: URL {
        let settings = UserDefaults.standard.persistentDomain(forName: "com.apple.screencapture") ?? [:]
        for key in ["location-screenshot", "location"] {
            guard let value = settings[key] as? String, !value.isEmpty else { continue }
            if let url = URL(string: value), url.isFileURL { return url }
            let path = (value as NSString).expandingTildeInPath
            if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        }
        return URL.desktopDirectory
    }

    private let folder: URL
    private let started = Date()
    private let stage: (URL) -> Bool
    private var stream: DirectoryEvents?
    private var seen: [UInt64: Date] = [:]

    init?(directory: URL, stage: @escaping (URL) -> Bool) {
        folder = directory.resolvingSymlinksInPath().standardizedFileURL
        self.stage = stage
        stream = DirectoryEvents(directory: folder) { [weak self] paths in
            self?.received(paths)
        }
        if stream == nil { return nil }
    }

    private func received(_ paths: [String]) {
        // 系统可能先写隐藏文件，后改名或补截图属性。只处理最终文件，合并同批事件。
        let candidates = Set(paths).compactMap { path -> URL? in
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard !url.lastPathComponent.hasPrefix("."),
                  url.deletingLastPathComponent().standardizedFileURL.path == folder.path,
                  UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
            return url
        }
        guard !candidates.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            for url in candidates { self?.addIfScreenshot(url) }
        }
    }

    private func addIfScreenshot(_ url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let created = attrs[.creationDate] as? Date, created >= started,
              let id = attrs[.systemFileNumber] as? UInt64, seen[id] != created,
              let bytes = attrs[.size] as? Int, bytes > 0,
              getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, XATTR_NOFOLLOW) > 0 ||
              getxattr(url.path, "com.apple.metadata:kMDItemScreenCaptureType", nil, 0, 0, XATTR_NOFOLLOW) > 0,
              stage(url) else { return }
        // 不因改名或元数据再次变更，把用户已拖出或清空的截图重新放回去。
        seen[id] = created
        if seen.count > 256, let oldest = seen.min(by: { $0.value < $1.value }) { seen[oldest.key] = nil }
    }
}

/// 流独立持有回调，停止后即使有排队中的事件，也不会访问已释放的 monitor。
private final class DirectoryEvents {
    private final class Callback: Sendable {
        let receive: @MainActor @Sendable ([String]) -> Void
        init(_ receive: @escaping @MainActor @Sendable ([String]) -> Void) { self.receive = receive }
    }
    private let stream: FSEventStreamRef

    init?(directory: URL, receive: @escaping @MainActor @Sendable ([String]) -> Void) {
        let callback = Callback(receive)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                if let info { _ = Unmanaged<Callback>.fromOpaque(info).retain() }
                return info
            }, release: { info in
                if let info { Unmanaged<Callback>.fromOpaque(info).release() }
            }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        defer { withExtendedLifetime(callback) {} }
        guard let stream = FSEventStreamCreate(nil, { _, info, count, paths, events, _ in
            guard let info else { return }
            let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
            let names = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            let relevant = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed |
                                  kFSEventStreamEventFlagItemXattrMod | kFSEventStreamEventFlagItemModified)
            let changed = (0..<count).compactMap { i -> String? in
                guard events[i] & UInt32(kFSEventStreamEventFlagItemIsFile) != 0,
                      events[i] & relevant != 0 else { return nil }
                return names[i] as? String
            }
            MainActor.assumeIsolated { callback.receive(changed) }
        }, &context, [directory.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.15, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
