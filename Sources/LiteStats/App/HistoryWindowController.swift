import AppKit
import LiteStatsCore
import SwiftUI

/// 复用主采样回调。没有打开历史窗口时不存在这个对象，也没有额外定时器。
@MainActor @Observable
final class EventUpdates {
    private(set) var revision = 0
    var reportRevision = 0
    private var lastUpdate: Date?

    func sample(active: Bool, now: Date) {
        if active {
            if let lastUpdate, now.timeIntervalSince(lastUpdate) < 5 { return }
            lastUpdate = now
        } else {
            guard lastUpdate != nil else { return }
            lastUpdate = nil
        }
        revision &+= 1
    }
}

/// 只在历史窗口内保留 ⌘R，不需要隐藏按钮或全局按键监听。
private final class HistoryWindow: NSWindow {
    let updates = EventUpdates()

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "r" {
            updates.reportRevision &+= 1
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 历史统计窗口。和设置窗口一样：只在打开时存在，关闭即释放 SwiftUI 图。
@MainActor
final class HistoryWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    let eventUpdates: EventUpdates

    init(store: HistoryStore, initialSelection: HistorySelection = .today, showEvents: Bool = false, initialAIAccountID: UUID? = nil) {
        let window = HistoryWindow(
            contentRect: NSRect(origin: .zero, size: HistoryView.size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false)
        eventUpdates = window.updates
        window.title = "LiteStats · " + L("history.title")
        WindowLayout.configure(window)
        window.minSize = NSSize(width: 820, height: 564)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)

        window.delegate = self
        let host = NSHostingView(rootView: HistoryView(store: store, eventUpdates: eventUpdates, initialSelection: initialSelection, showEvents: showEvents, initialAIAccountID: initialAIAccountID))
        host.sizingOptions = []
        host.frame = window.contentView?.bounds ?? .zero
        host.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不支持 nib") }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}
