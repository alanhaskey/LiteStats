import Foundation
import Observation

/// 界面语言。默认**跟随系统**，也可以在设置里手动指定。
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case chinese
    case english

    var id: String { rawValue }

    /// 设置里显示的名字
    @MainActor var title: String {
        switch self {
        case .system: return Localization.shared.t("language.system")
        case .chinese: return Localization.shared.t("language.chinese")
        case .english: return Localization.shared.t("language.english")
        }
    }

    /// 解析后的实际语言（`.system` 已按系统偏好展开）
    enum Resolved: String, Sendable {
        case chinese = "zh-Hans"
        case english = "en"

        var locale: Locale { Locale(identifier: rawValue) }
    }

    /// 按系统偏好解析。简体中文（含 zh、zh-Hans、zh-CN…）走中文，其余走英文。
    static func resolveSystem(_ preferred: [String] = Locale.preferredLanguages) -> Resolved {
        guard let first = preferred.first?.lowercased() else { return .english }
        return first.hasPrefix("zh") ? .chinese : .english
    }
}

/// 当前语言的进程级快照（带锁）。
///
/// 为什么需要它：`Localization` 是 `@MainActor @Observable`（供 SwiftUI 订阅），
/// 但纯函数、枚举、格式化器里也要取文案，从非隔离上下文访问会编译不过。
/// 这里存一份加锁的快照，配合全局函数 `L(_:)` 让任何上下文都能安全取文案。
final class LanguageStore: @unchecked Sendable {
    static let shared = LanguageStore()
    private let lock = NSLock()
    private var value: AppLanguage.Resolved = AppLanguage.resolveSystem()

    var current: AppLanguage.Resolved {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// 取一条文案（任意上下文可用）。SwiftUI 视图请在 body 里引用一次
/// `Localization.shared.resolved` 以订阅语言变化。
func L(_ key: String) -> String {
    Localization.text(key, language: LanguageStore.shared.current)
}

/// 带参数的文案
func L(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: L(key), arguments: arguments)
}

/// 文案表与查询入口。
///
/// 为什么不用 `.lproj` / `Localizable.strings`：只有中英两种语言，而**运行时切换**需要
/// 自己加载对应 bundle、还要处理缺失键。用一张代码内的表更简单 —— 键和两种语言写在一起，
/// 缺一条一眼就能看出来（自检里断言两种语言都不为空），切换语言只需换一个字段。
@Observable
@MainActor
final class Localization {
    static let shared = Localization()

    /// 用户在设置里选的语言
    var language: AppLanguage = .system {
        didSet {
            guard language != oldValue else { return }
            let next = Self.resolve(language)
            resolved = next
            LanguageStore.shared.current = next       // 供非隔离上下文查询
        }
    }

    private(set) var resolved: AppLanguage.Resolved = AppLanguage.resolveSystem() {
        didSet { LanguageStore.shared.current = resolved }
    }

    /// 纯查询（任意上下文可用）
    nonisolated static func text(_ key: String, language: AppLanguage.Resolved) -> String {
        guard let entry = table[key] else {
            assertionFailure("缺少文案：\(key)")
            return key
        }
        return language == .chinese ? entry.zh : entry.en
    }

    static func resolve(_ language: AppLanguage) -> AppLanguage.Resolved {
        switch language {
        case .system: return AppLanguage.resolveSystem()
        case .chinese: return .chinese
        case .english: return .english
        }
    }

    var isChinese: Bool { resolved == .chinese }
    var locale: Locale { resolved.locale }

    /// 取一条文案。读取时会访问 `resolved`，所以 SwiftUI 视图里调用它会自动订阅语言变化。
    func t(_ key: String) -> String {
        Self.text(key, language: resolved)
    }

    /// 带参数的文案（`%@` / `%.1f` 占位符）
    func t(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: t(key), arguments: arguments)
    }

    // MARK: - 日期 / 星期（跟随语言的区域格式，而不是硬编码"月/日"）

    private var calendar: Calendar = .current
    private var localeIdentifier: String { resolved.rawValue }

    func dateFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localeIdentifier)
        formatter.setLocalizedDateFormatFromTemplate(format)
        return formatter
    }

    func monthTitle(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localeIdentifier)
        formatter.setLocalizedDateFormatFromTemplate("yMMMM")
        return formatter.string(from: date)
    }

    func dayTitle(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localeIdentifier)
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }

    /// 日历表头：中文用「一…日」，英文用区域化的短星期名
    var weekdaySymbols: [String] {
        var symbols: [String]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localeIdentifier)
        symbols = formatter.shortWeekdaySymbols      // 周日开头
        // 首列改成周一
        let mondayFirst = Array(symbols.dropFirst()) + [symbols[0]]
        return isChinese ? ["一", "二", "三", "四", "五", "六", "日"] : mondayFirst
    }

    // MARK: - 文案表

    struct Entry {
        let zh: String
        let en: String
    }

    nonisolated static let table: [String: Entry] = [
        // 风扇策略
        "fan.status.authorizing": Entry(zh: "等待系统授权…", en: "Waiting for approval…"),
        "fan.status.cooling": Entry(zh: "系统保护中，解除后自动恢复", en: "System cooling · Auto-resume"),
        "fan.status.waiting": Entry(zh: "等待系统起转", en: "Waiting for system spin-up"),
        "fan.boostHelp": Entry(zh: "按接管时的系统目标加成。90°C 起至少 90% 转速，95°C 或热压力严重时全速。停转时等待系统起转。", en: "Boosts the system target at takeover. At least 90% speed from 90°C, full speed from 95°C or under serious thermal pressure. Waits for system spin-up."),
        "fan.target": Entry(zh: "目标", en: "Target"),
        "fan.status.checking": Entry(zh: "正在应用…", en: "Applying…"),
        "fan.status.stopping": Entry(zh: "正在恢复系统控制…", en: "Restoring system control…"),
        "fan.status.cancelled": Entry(zh: "已取消授权", en: "Approval cancelled"),
        "fan.status.authorization": Entry(zh: "服务不可用，请检查系统后台项目。", en: "Service unavailable. Check background items."),
        "fan.status.integrity": Entry(zh: "辅助程序不匹配，请使用完整应用。", en: "Use a matching packaged app."),
        "fan.status.invalid": Entry(zh: "请求无效或连接中断", en: "Invalid request or lost connection"),
        "fan.status.unavailable": Entry(zh: "风扇或温度数据不完整", en: "Missing fan or temperature data"),
        "fan.status.unsupported": Entry(zh: "该机型暂不支持调速", en: "Fan control unavailable on this Mac"),
        "fan.status.occupied": Entry(zh: "其他程序正在控制风扇", en: "Another app is controlling the fans"),
        "fan.status.overheat": Entry(zh: "温度保护已触发，手动控制已停止", en: "Thermal protection stopped manual control"),
        "fan.status.sensor": Entry(zh: "传感器异常，手动控制已停止", en: "Sensor error. Manual control stopped."),
        "fan.status.write": Entry(zh: "风扇拒绝写入", en: "Fan write rejected"),
        "fan.status.modeLost": Entry(zh: "未能保持手动模式，已停止控制", en: "Manual mode lost. Control stopped."),
        "fan.status.targetRejected": Entry(zh: "目标转速未生效，已停止控制", en: "Target not accepted. Control stopped."),
        "fan.status.stalled": Entry(zh: "转速未接近目标，已停止控制", en: "No RPM progress. Control stopped."),
        "fan.status.rampTimeout": Entry(zh: "调速超时，已停止控制", en: "RPM adjustment timed out. Control stopped."),
        "fan.status.adjusting": Entry(zh: "正在调速…", en: "Adjusting speed…"),
        "fan.status.confirming": Entry(zh: "正在确认目标…", en: "Checking target…"),
        "fan.status.restoration": Entry(zh: "无法确认已恢复自动调速。请立即尝试恢复，仍失败请关机。", en: "Automatic mode unconfirmed. Restore now or shut down if it fails."),
        "fan.automatic": Entry(zh: "系统控制", en: "System"),
        "fan.boost": Entry(zh: "散热增强", en: "Boost"),
        "fan.fixed": Entry(zh: "固定散热", en: "Fixed RPM"),
        "fan.noFan": Entry(zh: "未检测到风扇", en: "No fans detected"),
        "fan.index": Entry(zh: "风扇 %d", en: "Fan %d"),
        "fan.boostAmount": Entry(zh: "增强幅度", en: "Boost"),
        "fan.rpm": Entry(zh: "目标转速", en: "Target"),
        "fan.duration": Entry(zh: "定时", en: "Timer"),
        "fan.unlimited": Entry(zh: "不限时", en: "No limit"),
        "fan.restore": Entry(zh: "恢复系统控制", en: "Use system"),
        "fan.apply": Entry(zh: "应用", en: "Apply"),
        "fan.install": Entry(zh: "安装并应用", en: "Install & apply"),
        "fan.remove": Entry(zh: "卸载风扇服务", en: "Uninstall fan service"),
        "fan.removeQuestion": Entry(zh: "卸载后再次使用需重新授权。", en: "Using fan control again will require approval."),

        // 效率工具
        "tools.title": Entry(zh: "效率工具", en: "Tools"),
        "tools.monitor": Entry(zh: "监控", en: "Monitor"),
        "tools.screenshots": Entry(zh: "系统截图自动加入文件暂存", en: "Add new screenshots to the shelf"),
        "tools.shelf": Entry(zh: "文件暂存", en: "Shelf"),
        "tools.clipboard": Entry(zh: "剪贴板", en: "Clipboard"),
        "tools.fans": Entry(zh: "风扇控制", en: "Fan control"),
        "tools.pin": Entry(zh: "固定 / 取消固定", en: "Pin / unpin"),
        "tools.approach": Entry(zh: "靠近刘海暂存文件", en: "Bring files closer"),
        "tools.drop": Entry(zh: "拖入文件或文件夹", en: "Drop files or folders"),
        "tools.release": Entry(zh: "松开以暂存文件", en: "Release to stage files"),
        "tools.files": Entry(zh: "%d 项", en: "%d items"),
        "tools.dragZip": Entry(zh: "打包拖出", en: "Drag ZIP"),
        "tools.zipping": Entry(zh: "打包中…", en: "Zipping…"),
        "tools.zipError": Entry(zh: "打包失败，文件已保留", en: "ZIP failed. Files kept."),
        "tools.partial": Entry(zh: "拖出清单不完整，文件已保留", en: "Incomplete drag. Files kept."),
        "tools.dragAll": Entry(zh: "全部拖出", en: "Drag all"),
        "tools.dragSelected": Entry(zh: "拖出所选", en: "Drag selected"),
        "tools.reveal": Entry(zh: "在 Finder 中显示", en: "Show in Finder"),
        "tools.missing": Entry(zh: "文件不可用，请检查原文件或磁盘。", en: "File unavailable. Check the original or its volume."),
        "tools.remove": Entry(zh: "移除", en: "Remove"),
        "tools.clear": Entry(zh: "清空", en: "Clear"),
        "tools.search": Entry(zh: "搜索剪贴板", en: "Search clipboard"),
        "tools.favorites": Entry(zh: "收藏", en: "Favorites"),
        "tools.start": Entry(zh: "开始记录", en: "Start recording"),
        "tools.clearQuestion": Entry(zh: "清空本地剪贴板历史？此操作无法撤销。", en: "Clear local clipboard history? This cannot be undone."),
        "tools.keepFavorites": Entry(zh: "保留收藏", en: "Keep favorites"),
        "tools.clearAll": Entry(zh: "全部清空", en: "Clear all"),
        "tools.consent": Entry(zh: "仅记录开启后的复制内容。保存在本机，最近 100 条及收藏。跳过标记为敏感或临时的内容，但无法识别所有隐私信息。", en: "New copies only. Stores 100 recent items plus favorites on this Mac. Marked sensitive and transient items are skipped, but private content may still be saved."),
        "tools.wait": Entry(zh: "复制文字、图片或文件后在这里查看", en: "Copy text, images or files to see them here"),
        "tools.off": Entry(zh: "记录已暂停，可在设置中开启", en: "Recording paused. Resume in Settings."),
        "tools.noResults": Entry(zh: "没有匹配的内容", en: "No matching items"),
        "tools.kind.text": Entry(zh: "文本", en: "Text"),
        "tools.kind.code": Entry(zh: "代码", en: "Code"),
        "tools.kind.link": Entry(zh: "链接", en: "Link"),
        "tools.kind.files": Entry(zh: "文件", en: "Files"),
        "tools.kind.image": Entry(zh: "图片", en: "Image"),
        "tools.staged": Entry(zh: "已加入文件暂存", en: "Added to shelf"),
        "tools.storageError": Entry(zh: "无法读写本地记录，请检查磁盘或文件权限。", en: "Local storage unavailable. Check permissions and disk space."),
        "tools.access": Entry(zh: "记录已暂停。请在系统设置中允许 LiteStats 访问剪贴板，再重新开启。", en: "Paused. Allow clipboard access for LiteStats in System Settings, then enable again."),
        "tools.tooLarge": Entry(zh: "已跳过超大内容：图片 24 MB、文本 1 MB、文件 256 项。", en: "Skipped oversized item: 24 MB per image, 1 MB of text, or 256 files."),
        "tools.full": Entry(zh: "收藏已占满 128 MB，请先移除部分内容。", en: "Favorites fill the 128 MB limit. Remove some items first."),
        "tools.copiedImage": Entry(zh: "已复制图片", en: "Image copied"),
        "tools.copyImageHelp": Entry(zh: "点击复制图片和文件，按住 ⌥ 点击仅复制图片", en: "Click to copy the image and file. Option-click for image only."),
        "tools.copiedFiles": Entry(zh: "已复制文件", en: "Files copied"),
        "tools.copied": Entry(zh: "已复制", en: "Copied"),
        "tools.copyError": Entry(zh: "复制失败", en: "Could not copy"),

        // 菜单栏
        "menu.tooltip": Entry(zh: "LiteStats — 悬浮刘海查看系统状态", en: "LiteStats — hover the notch for system status"),
        "menu.history": Entry(zh: "历史统计", en: "History"),
        "menu.activityMonitor": Entry(zh: "活动监视器", en: "Activity Monitor"),
        "menu.settings": Entry(zh: "设置…", en: "Settings…"),
        "menu.quit": Entry(zh: "退出 LiteStats", en: "Quit LiteStats"),

        // 指标名（设置里的下拉）
        "metric.none": Entry(zh: "不显示", en: "None"),
        "metric.cpu": Entry(zh: "CPU 占用", en: "CPU usage"),
        "metric.memory": Entry(zh: "内存占用", en: "Memory usage"),
        "metric.gpu": Entry(zh: "GPU 占用", en: "GPU usage"),
        "metric.network": Entry(zh: "网络上下行", en: "Network"),
        "metric.disk": Entry(zh: "磁盘占用", en: "Disk usage"),
        "metric.temperature": Entry(zh: "CPU 温度", en: "CPU temperature"),
        "metric.fan": Entry(zh: "风扇转速", en: "Fan speed"),

        // 显示位置
        "display.auto": Entry(zh: "自动", en: "Automatic"),
        "display.main": Entry(zh: "主屏", en: "Main display"),
        "display.all": Entry(zh: "全部屏幕", en: "All displays"),
        "display.specific": Entry(zh: "指定屏幕", en: "Specific display"),
        "display.mainMark": Entry(zh: "主屏", en: "main"),
        "display.notchMark": Entry(zh: "有刘海", en: "notch"),
        "display.noNotchMark": Entry(zh: "无刘海", en: "no notch"),

        // 设置界面
        "settings.title": Entry(zh: "设置", en: "Settings"),
        "settings.measuring": Entry(zh: "测量中…", en: "Measuring…"),
        "settings.enabled": Entry(zh: "当前已启用", en: "Enabled"),
        "settings.disabled": Entry(zh: "当前未启用", en: "Not enabled"),
        "section.indicators": Entry(zh: "刘海常驻指示条", en: "Notch indicators"),
        "settings.leftMetric": Entry(zh: "左侧显示", en: "Left side"),
        "settings.rightMetric": Entry(zh: "右侧显示", en: "Right side"),
        "settings.earHeight": Entry(zh: "黑耳高度", en: "Indicator height"),
        "settings.resetEarHeight": Entry(zh: "恢复自动高度", en: "Reset to automatic height"),
        "settings.earWidth": Entry(zh: "黑耳长度", en: "Indicator width"),
        "settings.preview": Entry(zh: "预览", en: "Preview"),
        "settings.panelScale": Entry(zh: "悬浮窗缩放", en: "Panel scale"),
        "settings.resetScale": Entry(zh: "恢复到 100%", en: "Reset to 100%"),
        "section.display": Entry(zh: "显示位置", en: "Display"),
        "settings.showOn": Entry(zh: "显示在", en: "Show on"),
        "settings.screen": Entry(zh: "屏幕", en: "Screen"),
        "section.language": Entry(zh: "语言", en: "Language"),
        "settings.language": Entry(zh: "界面语言", en: "Language"),
        "language.system": Entry(zh: "跟随系统", en: "System"),
        "language.chinese": Entry(zh: "简体中文", en: "简体中文"),
        "language.english": Entry(zh: "English", en: "English"),
        "section.sampling": Entry(zh: "采样", en: "Sampling"),
        "settings.expandedInterval": Entry(zh: "展开时刷新", en: "Refresh when open"),
        "settings.collapsedInterval": Entry(zh: "收起时刷新", en: "Refresh when collapsed"),
        "interval.secondsFloat": Entry(zh: "%.1f 秒", en: "%.1f s"),
        "interval.secondsInt": Entry(zh: "%d 秒", en: "%d s"),
        "settings.notch": Entry(zh: "悬浮窗", en: "Panel"),
        "settings.ai": Entry(zh: "AI 监控", en: "AI monitoring"),
        "settings.monitor": Entry(zh: "监控与历史", en: "Monitoring"),
        "settings.startup": Entry(zh: "启动与菜单栏", en: "Startup & menu bar"),
        "settings.previewTitle": Entry(zh: "刘海预览", en: "Notch preview"),
        "history.rangeLabel": Entry(zh: "时间范围", en: "Date range"),
        "history.detailsLabel": Entry(zh: "数据明细", en: "Details"),
        "history.eventsLabel": Entry(zh: "异常事件", en: "Load events"),
        "section.general": Entry(zh: "通用", en: "General"),
        "settings.menuBarIcon": Entry(zh: "在菜单栏显示图标", en: "Show menu bar icon"),
        "settings.launchAtLogin": Entry(zh: "开机自动启动", en: "Launch at login"),
        "section.history": Entry(zh: "历史统计", en: "History"),
        "settings.historyNote": Entry(zh: "本地记录流量、CPU/GPU/内存与应用占用", en: "Records traffic, CPU/GPU/memory and per-app usage locally"),
        "settings.openHistory": Entry(zh: "打开历史统计…", en: "Open History…"),
        "section.about": Entry(zh: "关于", en: "About"),
        "settings.version": Entry(zh: "版本", en: "Version"),
        "settings.cost": Entry(zh: "本 App 开销", en: "This app's cost"),
        "settings.costValue": Entry(zh: "%.2f%% CPU · %.1f MB 物理占用", en: "%.2f%% CPU · %.1f MB physical"),
        "settings.quit": Entry(zh: "退出 LiteStats", en: "Quit LiteStats"),

        // 面板
        "panel.temperature": Entry(zh: "温度", en: "Temp"),
        "panel.fan": Entry(zh: "风扇", en: "Fans"),
        "panel.cores": Entry(zh: "%d 核", en: "%d cores"),
        "panel.userSystemIdle": Entry(zh: "用户 %@ · 系统 %@ · 空闲 %@", en: "User %@ · System %@ · Idle %@"),
        "panel.load": Entry(zh: "负载 %@", en: "Load %@"),
        "panel.vram": Entry(zh: "显存 %@", en: "VRAM %@"),
        "panel.unavailable": Entry(zh: "不可用", en: "N/A"),
        "panel.memory": Entry(zh: "内存", en: "Memory"),
        "panel.swap": Entry(zh: " · 交换 %@", en: " · swap %@"),
        "panel.cached": Entry(zh: " · 缓存 %@", en: " · cached %@"),
        "panel.network": Entry(zh: "网络", en: "Network"),
        "panel.gateway": Entry(zh: "网关 %@", en: "Gateway %@"),
        "connection.wifi": Entry(zh: "Wi-Fi", en: "Wi-Fi"),
        "connection.ethernet": Entry(zh: "以太网", en: "Ethernet"),
        "connection.cellular": Entry(zh: "蜂窝网络", en: "Cellular"),
        "connection.vpn": Entry(zh: "VPN", en: "VPN"),
        "connection.bridge": Entry(zh: "网桥", en: "Bridge"),
        "connection.bond": Entry(zh: "链路聚合", en: "Bond"),
        "connection.vlan": Entry(zh: "VLAN", en: "VLAN"),
        "connection.other": Entry(zh: "其他网络", en: "Other network"),
        "connection.unknown": Entry(zh: "网络", en: "Network"),
        "panel.noAddress": Entry(zh: "未分配地址", en: "No address"),
        "panel.uptime": Entry(zh: "已开机 %@", en: "Up %@"),
        "panel.diskEmpty": Entry(zh: "磁盘 —", en: "Disk —"),
        "panel.disk": Entry(zh: "磁盘 %@ 已用 · 可用 %@", en: "Disk %@ used · %@ free"),

        // 运行时长
        "panel.bootDate": Entry(zh: "上次启动：%@（开机时长含睡眠）", en: "Last boot: %@ (uptime includes sleep)"),
        "uptime.daysHoursMinutes": Entry(zh: "%d 天 %d 小时 %d 分", en: "%dd %dh %dm"),
        "uptime.hoursMinutes": Entry(zh: "%d 小时 %d 分", en: "%dh %dm"),
        "uptime.minutes": Entry(zh: "%d 分", en: "%dm"),

        // 异常事件
        "event.marker": Entry(zh: "有异常事件", en: "Load event"),
        "event.count": Entry(zh: "异常事件 · %d", en: "Events · %d"),
        "event.signal.thermal": Entry(zh: "热压力", en: "Thermal"),
        "event.hot": Entry(zh: "较高", en: "High"),
        "event.normal": Entry(zh: "正常", en: "Normal"),
        "event.cores": Entry(zh: "%.2f 核", en: "%.2f cores"),
        "event.status.recording": Entry(zh: "记录中", en: "Recording"),
        "event.status.recovered": Entry(zh: "已恢复", en: "Recovered"),
        "event.status.interrupted": Entry(zh: "记录中断", en: "Interrupted"),
        "event.empty": Entry(zh: "这个时段没有记录到持续高负载", en: "No sustained high load recorded for this period"),
        "event.rules": Entry(zh: "CPU ≥ 85%、GPU 或内存 ≥ 90%、总网速 ≥ 20 MB/s，或系统热压力较高，持续 5 秒才记录。", en: "Records at least 5 seconds of CPU ≥ 85%, GPU or memory ≥ 90%, traffic ≥ 20 MB/s, or high thermal pressure."),
        "event.open": Entry(zh: "查看事件现场", en: "View event details"),
        "event.retention": Entry(zh: "点击事件查看前后曲线和进程峰值。仅保存在本机，最多 30 天、64 条。", en: "Select an event for its timeline and process peaks. Up to 64 events kept locally for 30 days."),
        "event.done": Entry(zh: "完成", en: "Done"),
        "event.processPeaks": Entry(zh: "事件期间的进程峰值", en: "Process peaks during this event"),
        "event.noSample": Entry(zh: "无有效采样", en: "No valid sample"),
        "event.attribution": Entry(zh: "每项显示采样中占用最高的进程，不代表它是异常原因。CPU 以占用的核心数表示；网络是上下行合计。", en: "Shows the highest observed process per metric, not the cause. CPU is measured in cores. Traffic includes both directions."),
        "event.scene": Entry(zh: "现场曲线", en: "Timeline"),
        "event.peak": Entry(zh: "峰值", en: "Peak"),
        "event.threshold": Entry(zh: "虚线：触发阈值 %@　·　色块：事件时段", en: "Dashed: threshold %@  ·  Shaded: event interval"),

        // 历史统计
        "history.previousDay": Entry(zh: "前一天", en: "previous day"),
        "history.previousWeek": Entry(zh: "前 7 天", en: "prior 7 days"),
        "history.previousMonth": Entry(zh: "上月", en: "last month"),
        "history.cpuAverage": Entry(zh: "CPU 平均占用", en: "Avg CPU"),
        "history.traffic": Entry(zh: "网络流量", en: "Network traffic"),
        "history.cpuTime": Entry(zh: "CPU 时间", en: "CPU time"),
        "history.hours": Entry(zh: "%d 小时", en: "%d h"),
        "history.unchanged": Entry(zh: "持平", en: "No change"),
        "history.seconds": Entry(zh: "%d 秒", en: "%d sec"),
        "history.back": Entry(zh: "返回上一级", en: "Go back"),
        "history.chooseDay": Entry(zh: "打开日历选择日期", en: "Choose a date"),
        "history.customDay": Entry(zh: "指定日期", en: "Custom"),
        "history.recorded": Entry(zh: "记录 %@", en: "Tracked %@"),
        "history.noComparison": Entry(zh: "暂无可对比的时段", en: "No matching hours yet"),
        "history.compare": Entry(zh: "较%@ · 对比 %d 个有共同记录的小时", en: "vs. %@ · %d matched past hours"),
        "history.ofMemory": Entry(zh: "占物理内存 %@", en: "%@ of physical memory"),
        "history.points": Entry(zh: "%+.1f 个百分点", en: "%+.1f pp"),
        "history.allDay": Entry(zh: "查看全天", en: "Full day"),
        "history.byMetric": Entry(zh: "按%@排序", en: "By %@"),
        "history.process": Entry(zh: "应用 / 进程", en: "App / Process"),
        "history.hourExpired": Entry(zh: "应用的小时明细保留 %d 天，请切回全天查看应用排行。", en: "Hourly app history is kept for %d days. Switch to Full day for daily rankings."),
        "history.dayExpired": Entry(zh: "应用排行保留 %d 天，系统汇总仍可查看。", en: "App rankings are kept for %d days. System totals remain available."),
        "history.noMetricRecords": Entry(zh: "这个时段没有%@记录", en: "No data for %@ in this period"),
        "history.updated": Entry(zh: "更新于 %@", en: "Updated %@"),
        "history.hourly": Entry(zh: "每小时", en: "Hourly"),
        "history.daily": Entry(zh: "每天", en: "Daily"),
        "history.highest": Entry(zh: "最高", en: "Highest"),
        "history.clickHour": Entry(zh: "点击柱形查看该小时详情", en: "Click a bar for hourly details"),
        "history.clickDay": Entry(zh: "点击柱形查看当天详情", en: "Click a bar to explore that day"),
        "history.title": Entry(zh: "历史统计", en: "History"),
        "history.today": Entry(zh: "今天", en: "Today"),
        "history.last7": Entry(zh: "近 7 天", en: "Last 7 days"),
        "history.thisMonth": Entry(zh: "本月", en: "This month"),
        "history.download": Entry(zh: "网络下载", en: "Downloaded"),
        "history.upload": Entry(zh: "网络上行", en: "Uploaded"),
        "history.cpuTotal": Entry(zh: "CPU 累计", en: "CPU total"),
        "history.memoryPeak": Entry(zh: "内存峰值", en: "Peak memory"),
        "history.networkTotal": Entry(zh: "上传 + 下载", en: "Upload + download"),
        "history.memoryAverage": Entry(zh: "内存均值", en: "Memory avg"),
        "history.hourlyLoad": Entry(zh: "各时段负载", en: "Load by hour"),
        "history.dailyLoad": Entry(zh: "每天负载", en: "Load by day"),
        "history.peak": Entry(zh: "峰值 %@ · %@", en: "Peak %@ · %@"),
        "history.peakHourSuffix": Entry(zh: "%@ 时段", en: "%@ hour"),
        "history.noRecords": Entry(zh: "这段时间还没有记录", en: "No data for this period"),
        "history.appRanking": Entry(zh: "应用排行", en: "Top apps"),
        "history.noAppRecords": Entry(zh: "这段时间还没有按应用的记录", en: "No per-app data for this period"),
        "history.localStorage": Entry(zh: "本地存储 %@", en: "Local storage %@"),
        "history.clear": Entry(zh: "清空数据", en: "Clear data"),
        "history.clearTitle": Entry(zh: "确定清空系统历史统计？", en: "Clear system history?"),
        "history.clearConfirm": Entry(zh: "清空", en: "Clear"),
        "history.cancel": Entry(zh: "取消", en: "Cancel"),
        "history.clearMessage": Entry(
            zh: "会永久删除本地的系统统计、应用占用记录和异常事件。",
            en: "Permanently delete all local system history, app usage and load events."),
        "history.cleared": Entry(zh: "已清空", en: "Cleared"),
        "history.clearFailed": Entry(zh: "清空失败：%@", en: "Clear failed: %@"),
        "history.noRecord": Entry(zh: "无记录", en: "No data"),
        "history.coreHours": Entry(zh: "%.1f 核·时", en: "%.1f core·h"),
        "history.coreMinutes": Entry(zh: "%.0f 核·分", en: "%.0f core·min"),
        "history.coreSeconds": Entry(zh: "%.1f 核·秒", en: "%.1f core·s"),
        "history.metricCPU": Entry(zh: "CPU", en: "CPU"),
        "history.metricNetwork": Entry(zh: "网络", en: "Network"),
        "history.metricMemory": Entry(zh: "内存", en: "Memory"),

        // 开机自启状态
        "launch.registered": Entry(zh: "已通过系统登录项注册", en: "Registered as a login item"),
        "launch.agent": Entry(zh: "已写入 LaunchAgent", en: "Added a LaunchAgent"),
        "launch.off": Entry(zh: "已关闭（原本未启用）", en: "Off (was not enabled)"),
        "launch.removed": Entry(zh: "已从系统登录项移除", en: "Removed from login items"),
        "launch.removedAgent": Entry(zh: "已删除 LaunchAgent", en: "Removed the LaunchAgent"),
        "launch.tooOld": Entry(zh: "系统版本低于 13", en: "requires macOS 13 or later"),
        "launch.noExecutable": Entry(zh: "找不到可执行文件路径", en: "could not locate the executable"),
        "launch.failed": Entry(zh: "设置失败：%@", en: "Failed: %@"),
        "launch.removeFailed": Entry(zh: "移除登录项失败：%@", en: "Could not remove the login item: %@"),
        "launch.deleteFailed": Entry(zh: "删除 LaunchAgent 失败：%@", en: "Could not delete the LaunchAgent: %@"),
        "launch.join": Entry(zh: "；", en: "; "),

        // 提示框
        "alert.historyUnavailable": Entry(zh: "历史统计不可用", en: "History unavailable"),
        "alert.historyStorageFailed": Entry(
            zh: "创建本地存储目录失败：\n\n%@\n\n路径：%@",
            en: "Could not create the local storage folder:\n\n%@\n\nPath: %@"),
        "alert.historyNotInitialized": Entry(zh: "本地存储尚未初始化。", en: "Local storage has not been initialized."),
        "alert.retry": Entry(zh: "重试", en: "Retry"),
        "alert.close": Entry(zh: "关闭", en: "Close"),
    ]
}
