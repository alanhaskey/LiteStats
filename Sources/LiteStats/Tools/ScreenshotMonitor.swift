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
