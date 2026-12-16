import AppKit

/// 承载灵动岛内容的浮层窗口。
///
/// 关键点：
/// 1. `level = .statusBar(25)` 高于菜单栏（`.mainMenu = 24`），否则窗口会被菜单栏挡住、悬浮事件也收不到；
///    但仍低于 `.popUpMenu(101)` 与屏保，不会挡住系统弹窗。
/// 2. `constrainFrameRect` 必须重写：AppKit 默认会把窗口往下压、避免遮挡菜单栏，
///    会让"贴着屏幕顶部"的岛颈错位。
/// 3. `.nonactivatingPanel` 保证鼠标悬浮/点击不会抢走当前 App 的焦点。
final class NotchPanel: NSPanel {
    var allowsTyping = false
    override var canBecomeKey: Bool { allowsTyping }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect) {
        super.init(contentRect: frame,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        isFloatingPanel = true
        // 剪贴板页只有搜索框需要键盘，点击历史记录不能截走前台应用的 ⌘V。
        becomesKeyOnlyIfNeeded = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        isMovableByWindowBackground = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        // 必须接收鼠标事件，否则无法做悬浮检测
        ignoresMouseEvents = false
        // 不出现在窗口菜单 / 不参与截图以外的特殊处理
        isExcludedFromWindowsMenu = true
    }

    /// 搜索后点选记录时，结束编辑并把键盘交回之前的应用，不改变固定/展开状态。
    func endClipboardEditing() {
        guard isKeyWindow, isVisible else { return }
        makeFirstResponder(nil)
        orderOut(nil)
        orderFrontRegardless()
    }

    /// 允许窗口贴合/越出菜单栏区域
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// 容器视图：纯透明层，只把 SwiftUI 内容铺满。
final class PanelContainerView: NSView {
    var onEnter: (() -> Bool)?
    var onExit: (() -> Void)?
    var onFiles: (([URL]) -> Bool)?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource == nil, FileApproach.hasFiles(sender.draggingPasteboard) else { return [] }
        let mask = sender.draggingSourceOperationMask
        let operation: NSDragOperation = mask.contains(.copy) ? .copy : (mask.contains(.generic) ? .generic : [])
        guard !operation.isEmpty, onEnter?() == true else { return [] }
        return operation
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { onExit?() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !draggingUpdated(sender).isEmpty }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard sender.draggingSource == nil else { return false }
        return onFiles?(Workspace.fileURLs(sender.draggingPasteboard)) == true
    }
    // 允许"第一次点击"直接生效（即使 App 未激活）
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
