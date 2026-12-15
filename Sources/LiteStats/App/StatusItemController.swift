import AppKit

/// 菜单只提供窗口和系统操作入口，工具页只从悬浮窗进入。
@MainActor
final class StatusItemController: NSObject {
    private let statusItem: NSStatusItem
    private let onOpenSettings: () -> Void
    private let onOpenHistory: () -> Void

    init(onOpenSettings: @escaping () -> Void, onOpenHistory: @escaping () -> Void) {
        self.onOpenSettings = onOpenSettings
        self.onOpenHistory = onOpenHistory
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent",
                                   accessibilityDescription: "LiteStats")
            button.image?.isTemplate = true
            button.toolTip = Localization.shared.t("menu.tooltip")
        }

        let menu = NSMenu()
        statusItem.menu = menu
        buildMenu(menu)
    }

    /// 语言切换后重建菜单（NSMenuItem 的标题建好就固定了）
    func rebuildMenu() {
        guard let menu = statusItem.menu else { return }
        menu.removeAllItems()
        buildMenu(menu)
    }

    /// 设置里关掉"菜单栏图标"时调用
    func remove() {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    var menuTitles: [String] { statusItem.menu?.items.map(\.title) ?? [] }

    private func buildMenu(_ menu: NSMenu) {
        let history = NSMenuItem(title: L("menu.history"), action: #selector(openHistory), keyEquivalent: "h")
        history.target = self
        menu.addItem(history)

        let activity = NSMenuItem(title: Localization.shared.t("menu.activityMonitor"),
                                  action: #selector(openActivityMonitor), keyEquivalent: "")
        activity.target = self
        menu.addItem(activity)

        let settings = NSMenuItem(title: Localization.shared.t("menu.settings"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: Localization.shared.t("menu.quit"),
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    @objc private func openSettings() {
        onOpenSettings()
    }

    /// 打开系统自带的「活动监视器」
    @objc private func openActivityMonitor() {
        SystemApp.openActivityMonitor()
    }

    @objc private func openHistory() {
        onOpenHistory()
    }
}
