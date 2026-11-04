import AppKit

/// 打开 macOS 自带 App（目前只有活动监视器）。
///
/// 用 bundle id 反查路径，而不是写死 `/System/Applications/...`：
/// 系统 App 在旧版本位于 `/Applications/Utilities/`、新版本在 `/System/Applications/Utilities/`，
/// 反查能自动适配，查不到再退回两个常见路径。
enum SystemApp {
    static let activityMonitorBundleID = "com.apple.ActivityMonitor"

    static let activityMonitorFallbackPaths = [
        "/System/Applications/Utilities/Activity Monitor.app",
        "/Applications/Utilities/Activity Monitor.app",
    ]

    /// 活动监视器的位置；都找不到时为 nil
    static func activityMonitorURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: activityMonitorBundleID) {
            return url
        }
        for path in activityMonitorFallbackPaths where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// 打开活动监视器；返回是否成功发起
    @discardableResult
    static func openActivityMonitor() -> Bool {
        guard let url = activityMonitorURL() else {
            NSSound.beep()
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error {
                FileHandle.standardError.write(Data("LiteStats: 打开活动监视器失败 \(error)\n".utf8))
            }
        }
        return true
    }
}
