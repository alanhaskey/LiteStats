import CoreServices
import Foundation

/// 流独立持有回调，停止后即使有排队中的事件，也不会访问已释放的 monitor。
final class DirectoryEvents {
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
                                  kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemXattrMod | kFSEventStreamEventFlagItemModified)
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
