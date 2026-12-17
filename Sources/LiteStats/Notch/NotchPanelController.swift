import AppKit
import LiteStatsCore
import SwiftUI

/// SwiftUI 侧观察的呈现状态（窗口 frame 由 AppKit 控制，这里只管绘制与动画）。
@MainActor
@Observable
final class PanelPresentation {
    enum Page { case monitor, shelf, clipboard, fans }
    var page: Page = .monitor { didSet { if oldValue != page { onPage?(page) } } }
    var receiving = false
    var workspace: Workspace?
    var onPage: ((Page) -> Void)?
    var isExpanded: Bool = false
    /// 视图树是否挂载。收起时**要等形变退回刘海之后**才卸载，
    /// 这样收起方向也能看到"水滴收回去"而不是直接消失（收起后立刻卸载，回到低常驻内存）。
    var isContentMounted: Bool = false
    var isPinned: Bool = false
    /// 形变进度：0 = 轮廓与物理刘海完全重合（隐形），1 = 完整面板。由弹簧动画驱动。
    var islandProgress: CGFloat = 0
    var layout: PanelLayout

    init(layout: PanelLayout) {
        self.layout = layout
    }
}

/// 只在同一小块区域停住才算悬浮。相对起点判断，慢慢横穿也不能累计停留时间。
struct HoverDwell {
    private var anchor: CGPoint?
    private var since: TimeInterval = 0

    mutating func update(at point: CGPoint?, now: TimeInterval) -> Bool {
        guard let point else {
            anchor = nil
            return false
        }
        guard let anchor, hypot(point.x - anchor.x, point.y - anchor.y) <= 6 else {
            self.anchor = point
            since = now
            return false
        }
        // 100 ms 轮询下约三拍，留少量调度抖动余量。
        return now - since >= 0.28
    }
}

/// 灵动岛面板控制器：负责窗口生命周期、悬浮状态机、屏幕变化重算。
///
/// 悬浮检测**只用轮询**（0.1 s 一次 `NSEvent.mouseLocation` 命中判定），不用 NSTrackingArea：
/// - 轮询是确定性的：状态 = f(鼠标位置)，不存在"鼠标已停在窗口内但没收到 enter 事件"的漏判；
/// - 窗口在收起/展开之间改尺寸时，tracking area 的 enter/exit 顺序很容易错乱导致抖动；
/// - 代价极低（一次 CGRect 判定，实测 <0.05% CPU）。
@MainActor
final class NotchPanelController {
    enum State: Equatable { case collapsed, expanded }

    private(set) var state: State = .collapsed
    private(set) var layout: PanelLayout
    var onPageLayout: ((PanelPresentation.Page) -> Void)?
    let presentation: PanelPresentation

    /// 展开/收起回调（用于切换采样频率）
    var onStateChanged: ((State) -> Void)?

    private let panel: NotchPanel
    private let hosting: NSHostingView<PanelRootView>
    private let container = PanelContainerView(frame: .zero)
    /// 收起态常驻指示条（纯 AppKit 绘制，不拉起 SwiftUI 渲染管线）
    private let indicatorView = NotchIndicatorView(frame: .zero)
    private var leftMetric: IndicatorMetric = .none
    private var rightMetric: IndicatorMetric = .none

    private let dropHint = DropHint()
    private var dragState = FileApproach()
    private var dragMonitor: Any?
    private var dragTimer: Timer?
    private var lastDragMotion: TimeInterval = -.infinity
    private var beforeDrag: PanelPresentation.Page?
    private var pollTimer: Timer?
    private var dwell = HoverDwell()
    private var pendingCollapse: DispatchWorkItem?
    private var clickMonitor: Any?
    /// 关闭后不再响应真实鼠标位置（`--selftest` 用，保证测试可复现，不受物理鼠标位置影响）
    var hoverEnabled = true
    /// 展开后需要等待内容动画播完再改窗口尺寸，用代号避免快速切换时错序
    private var transitionGeneration = 0

    // 时序参数
    private let pollInterval: TimeInterval = 0.1
    private let collapseDelay: TimeInterval = 0.35
    /// 展开形变：弹簧（略微回弹 = "水滴"落定感）
    private let expandAnimation: TimeInterval = 0.46
    /// 收起：稍微干脆一点
    private let collapseAnimation: TimeInterval = 0.22

    init(layout: PanelLayout, service: MonitorService, workspace: Workspace? = nil) {
        self.layout = layout
        self.presentation = PanelPresentation(layout: layout)
        self.panel = NotchPanel(frame: layout.collapsedFrame)
        self.hosting = NSHostingView(rootView: PanelRootView(service: service, presentation: presentation))

        container.frame = CGRect(origin: .zero, size: layout.collapsedFrame.size)
        container.autoresizingMask = [.width, .height]
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        // 由我们显式控制尺寸（窗口 frame 与 SwiftUI 内容尺寸严格对应），
        // 不让 hosting view 按内容固有尺寸反向撑大自己
        hosting.sizingOptions = []
        container.addSubview(hosting)

        indicatorView.frame = container.bounds
        indicatorView.autoresizingMask = [.width, .height]
        container.addSubview(indicatorView) // 在 SwiftUI 之上

        panel.contentView = container

        presentation.workspace = workspace
        refreshShelfBadge()
        presentation.onPage = { [weak self] page in
            self?.onPageLayout?(page)
            self?.panel.allowsTyping = page == .clipboard
            if page != .clipboard { self?.panel.makeFirstResponder(nil) }
        }
        if workspace != nil {
            if NSEvent.pressedMouseButtons & 1 == 0 { dragState.finish(count: NSPasteboard(name: .drag).changeCount) }
            container.registerForDraggedTypes(FileApproach.types)
            container.onEnter = { [weak self] in self?.receiveDrag() ?? false }
            container.onExit = { [weak self] in self?.endApproach() }
            container.onFiles = { [weak self] urls in
                guard let self, let workspace = self.presentation.workspace else { return false }
                let accepted = workspace.stage(urls)
                self.endApproach(dropped: accepted)
                return accepted
            }
        }
        installClickMonitor()
    }

    // MARK: - 生命周期

    func start() {
        panel.setFrame(layout.collapsedFrame, display: true)
        panel.orderFrontRegardless()
        startPolling()
        // 不监听键盘。只在外部开始拖动时加速检测；无事件权限时原有轮询仍工作。
        if presentation.workspace != nil, dragMonitor == nil {
            dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self, self.hoverEnabled, self.presentation.workspace?.shelfEnabled == true else { return }
                if event.type == .leftMouseUp {
                    if (self.dragTimer != nil || self.presentation.receiving) && NSEvent.pressedMouseButtons & 1 == 0 {
                        self.finishDragTracking()
                    }
                } else {
                    self.lastDragMotion = ProcessInfo.processInfo.systemUptime
                    if self.dragTimer == nil { _ = self.pollDrag(NSEvent.mouseLocation) }
                }
            }
        }
    }

    func stop() {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor); self.dragMonitor = nil }
        finishDragTracking()
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
        dwell = HoverDwell()
        cancelPendingCollapse()
        pollTimer?.invalidate()
        pollTimer = nil
        panel.orderOut(nil)
    }

    private func startPolling() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // 用 .common 模式，菜单栏/滚动跟踪期间也要继续跑
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    // MARK: - 状态机

    func show(_ page: PanelPresentation.Page) {
        presentation.isPinned = true
        if state == .expanded { presentation.page = page }
        else { apply(state: .expanded, animated: true, requestedPage: page) }
    }

    @discardableResult private func receiveDrag() -> Bool {
        guard let workspace = presentation.workspace, workspace.shelfEnabled, workspace.available, !workspace.exporting else { return false }
        dropHint.hide()
        cancelPendingCollapse()
        if presentation.receiving { return true }
        beforeDrag = presentation.page
        presentation.receiving = true
        presentation.page = .shelf
        if state == .collapsed { apply(state: .expanded, animated: true) }
        return true
    }

    private func endApproach(dropped: Bool = false) {
        dropHint.hide()
        guard presentation.receiving else { return }
        presentation.receiving = false
        refreshShelfBadge()
        presentation.page = dropped ? .shelf : (beforeDrag ?? .monitor)
        beforeDrag = nil
    }

    private func finishDragTracking() {
        dragTimer?.invalidate()
        dragTimer = nil
        lastDragMotion = -.infinity
        dragState.finish(count: NSPasteboard(name: .drag).changeCount)
        endApproach()
    }

    private func pollDrag(_ mouse: CGPoint) -> Bool {
        guard let workspace = presentation.workspace else { return false }
        if workspace.exporting {
            if dragTimer != nil || presentation.receiving { finishDragTracking() }
            cancelPendingCollapse()
            return true
        }
        // 触控板拖移时按键位可能短暂清零，不能在同一拖放途中把当前板标记为已结束。
        let dragging = NSEvent.pressedMouseButtons & 1 != 0 || ProcessInfo.processInfo.systemUptime - lastDragMotion < 0.15
        guard workspace.shelfEnabled, dragging else {
            if dragTimer != nil || presentation.receiving { finishDragTracking() }
            return false
        }
        if dragTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 40, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.hoverEnabled else { return }
                    _ = self.pollDrag(NSEvent.mouseLocation)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            dragTimer = timer
        }
        dwell = HoverDwell()
        if presentation.receiving && layout.keepsExpanded(point: mouse) { return true }
        if presentation.receiving { endApproach() }
        let phase = FileApproach.phase(at: mouse, layout: layout)
        guard phase != .far else { dropHint.hide(); return false }
        let board = NSPasteboard(name: .drag)
        let count = board.changeCount
        guard count != workspace.lastExportCount, dragState.recognize(count: count, hasFiles: FileApproach.hasFiles(board)) else {
            dropHint.hide(); return false
        }
        if phase == .receive { return receiveDrag() }
        if state == .collapsed { dropHint.show(layout) }
        return false
    }

    private func poll() {
        guard hoverEnabled else { return }
        let mouse = NSEvent.mouseLocation
        if pollDrag(mouse) { return }
        if state == .collapsed {
            let badge = indicatorView.stagedCount > 0 && !layout.usesSlot && !layout.rightEarActive
                && abs(mouse.x - layout.geometry.notchRect.maxX - 13) <= 8
                && abs(mouse.y - layout.geometry.notchRect.midY) <= 7
            let eligible = (layout.shouldExpand(point: mouse) || badge) && NSEvent.pressedMouseButtons == 0
            if dwell.update(at: eligible ? mouse : nil, now: ProcessInfo.processInfo.systemUptime) {
                apply(state: .expanded, animated: true)
            }
        } else {
            if presentation.isPinned || layout.keepsExpanded(point: mouse) {
                cancelPendingCollapse()
            } else {
                scheduleCollapse()
            }
        }
    }

    private func scheduleCollapse() {
        guard pendingCollapse == nil, state == .expanded else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingCollapse = nil
                guard !self.presentation.isPinned, self.presentation.workspace?.exporting != true,
                      !self.layout.keepsExpanded(point: NSEvent.mouseLocation) else { return }
                self.apply(state: .collapsed, animated: true)
            }
        }
        pendingCollapse = work
        DispatchQueue.main.asyncAfter(deadline: .now() + collapseDelay, execute: work)
    }

    private func cancelPendingCollapse() {
        pendingCollapse?.cancel()
        pendingCollapse = nil
    }

    /// 唯一改状态的地方。窗口尺寸变化与内容动画的顺序在这里保证：
    /// - 展开：先把窗口撑大（此时内容还是透明的），再动画把内容淡入；
    /// - 收起：先动画淡出，动画结束后再把窗口缩回去（否则内容会被瞬间裁掉，出现闪断）。
    private func apply(state newState: State, animated: Bool, requestedPage: PanelPresentation.Page? = nil) {
        transitionGeneration += 1
        let generation = transitionGeneration
        dwell = HoverDwell()
        cancelPendingCollapse()
        guard newState != state else { return }
        state = newState
        Trace.log("state=\(newState) mouse=\(NSEvent.mouseLocation) frame=\(NSStringFromRect(panel.frame))")
        onStateChanged?(newState)

        switch newState {
        case .expanded:
            // 每次真正展开时看实时引用，不依赖可能延迟一拍的角标。明确入口与拖放优先。
            let hasFiles = presentation.workspace.map { $0.shelfEnabled && !$0.files.isEmpty } ?? false
            presentation.page = requestedPage ?? (presentation.receiving || hasFiles ? .shelf : .monitor)
            panel.allowsTyping = presentation.page == .clipboard
            panel.setFrame(layout.expandedFrame, display: true)
            container.frame = CGRect(origin: .zero, size: layout.expandedFrame.size)
            hosting.frame = container.bounds
            // 先把视图以「进度 0」（与物理刘海完全重合、不可见）挂上去。
            presentation.islandProgress = 0
            presentation.isContentMounted = true
            if animated {
                // ⚠️ 必须等一帧再启动动画：
                // 如果在同一轮 runloop 里同时"挂载视图"和"把进度设成 1"，
                // SwiftUI 首次渲染看到的就是终值，没有起始值可插值 → 表现为"直接出现"。
                // 隔一次 main queue 让 SwiftUI 先用 p=0 渲染一帧，弹簧才有起点。
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.state == .expanded else { return }
                        // 形变用弹簧：岛颈先横向铺开、面板体随后坠下，落定时略微回弹
                        // （阻尼 0.72 + 响应 0.46 ≈ 苹果那种"液体落定"的手感）
                        withAnimation(.spring(response: self.expandAnimation, dampingFraction: 0.72)) {
                            self.presentation.isExpanded = true
                            self.presentation.islandProgress = 1
                        }
                    }
                }
            } else {
                presentation.isExpanded = true
                presentation.islandProgress = 1
            }
            // 黑耳同步收进物理刘海（和水滴形变同时开始，时长对齐）
            indicatorView.setEarProgress(0, animated: animated, duration: 0.34)

        case .collapsed:
            refreshShelfBadge()
            endApproach()
            panel.allowsTyping = false
            panel.makeFirstResponder(nil)
            // 黑耳同步长回来
            indicatorView.setEarProgress(1, animated: animated, duration: 0.30)
            if animated {
                withAnimation(.easeInOut(duration: collapseAnimation)) {
                    presentation.islandProgress = 0
                    presentation.isExpanded = false
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + collapseAnimation) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.transitionGeneration == generation, self.state == .collapsed else { return }
                        self.panel.setFrame(self.layout.collapsedFrame, display: true)
                        self.container.frame = CGRect(origin: .zero, size: self.layout.collapsedFrame.size)
                        self.hosting.frame = self.container.bounds
                        self.indicatorView.frame = self.container.bounds
                        self.presentation.isContentMounted = false
                        self.presentation.page = .monitor
                    }
                }
            } else {
                presentation.islandProgress = 0
                presentation.isExpanded = false
                presentation.isContentMounted = false
                presentation.page = .monitor
                panel.setFrame(layout.collapsedFrame, display: true)
                container.frame = CGRect(origin: .zero, size: layout.collapsedFrame.size)
                hosting.frame = container.bounds
                indicatorView.frame = container.bounds
            }
        }
    }

    // MARK: - 交互

    /// 点击灵动岛：未展开→展开并固定；已展开→切换固定状态。
    private func installClickMonitor() {
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if self.state == .expanded, self.presentation.workspace != nil {
                let top = self.panel.frame.height - event.locationInWindow.y
                let aiStart = self.layout.bandHeight + (Theme.toolsHeight + Theme.bodyHeight - Theme.padding) * self.layout.contentScale
                if top >= aiStart, !AIMonitor.shared.visible.isEmpty { return event }
                if top >= self.layout.bandHeight && (self.presentation.page != .monitor || top < self.layout.bandHeight + Theme.toolsHeight * self.layout.contentScale) { return event }
            }
            self.handleClick()
            return nil // 自己消化掉，不再往下传
        }
    }

    private func handleClick() {
        Trace.log("click mouse=\(NSEvent.mouseLocation) state=\(state) pinned=\(presentation.isPinned)")
        if state == .collapsed {
            presentation.isPinned = true
            apply(state: .expanded, animated: true)
        } else {
            presentation.isPinned.toggle()
            if !presentation.isPinned, !layout.keepsExpanded(point: NSEvent.mouseLocation) {
                scheduleCollapse()
            }
        }
    }

    /// 关闭轮询定时器本身（不只是跳过判定），用于开销归因
    func setPollingEnabled(_ enabled: Bool) {
        hoverEnabled = enabled
        if enabled {
            startPolling()
        } else {
            pollTimer?.invalidate()
            pollTimer = nil
            finishDragTracking()
            dwell = HoverDwell()
            cancelPendingCollapse()
        }
    }

    /// 面板按钮用：立刻收起（忽略固定状态）
    func collapseNow() {
        presentation.isPinned = false
        apply(state: .collapsed, animated: true)
    }

    /// 从菜单栏触发的展开：固定住，否则鼠标不在刘海上会立刻又收起
    func expandPinned() {
        presentation.isPinned = true
        apply(state: .expanded, animated: true)
    }

    // MARK: - 屏幕变化

    /// 应用新布局（设置界面改动、屏幕变化都走这里）：重算窗口 frame + 重配指示条。
    func applyLayout(_ newLayout: PanelLayout) {
        dwell = HoverDwell()
        layout = newLayout
        presentation.layout = newLayout
        indicatorView.configure(layout: newLayout, leftMetric: leftMetric, rightMetric: rightMetric)

        switch state {
        case .collapsed:
            panel.setFrame(newLayout.collapsedFrame, display: true)
            container.frame = CGRect(origin: .zero, size: newLayout.collapsedFrame.size)
            indicatorView.setEarProgress(1, animated: false, duration: 0)
        case .expanded:
            panel.setFrame(newLayout.expandedFrame, display: true)
            container.frame = CGRect(origin: .zero, size: newLayout.expandedFrame.size)
            indicatorView.setEarProgress(0, animated: false, duration: 0)
        }
        hosting.frame = container.bounds
        indicatorView.frame = container.bounds
    }

    /// 设置界面改动指示条内容时调用
    func applyIndicators(left: IndicatorMetric, right: IndicatorMetric) {
        leftMetric = left
        rightMetric = right
        indicatorView.configure(layout: layout, leftMetric: left, rightMetric: right)
        indicatorView.setEarProgress(state == .expanded ? 0 : 1, animated: false, duration: 0)
        Trace.log("indicators left=\(left.rawValue) right=\(right.rawValue) collapsed=\(NSStringFromRect(layout.collapsedFrame))")
    }

    /// 每拍把数据推给指示条（纯 AppKit 重绘，1 Hz）
    private func refreshShelfBadge() {
        guard let workspace = presentation.workspace else { return }
        indicatorView.stagedCount = workspace.shelfEnabled ? workspace.files.count : 0
    }

    func updateIndicator(_ snapshot: SystemSnapshot?) {
        refreshShelfBadge()
        indicatorView.update(snapshot: snapshot)
    }

    var indicatorIsActive: Bool { indicatorView.isActive }
    /// 耳朵伸出程度（1 = 收起态完全伸出，0 = 展开态收进刘海），供自检断言
    var indicatorEarProgress: CGFloat { indicatorView.earProgress }

    /// 供 `--selftest` 使用：手动设定形变进度，用来导出中间帧检查"水滴"形状
    func setMorphProgressForTest(_ progress: CGFloat) {
        presentation.islandProgress = progress
    }

    /// 供 `--selftest` 使用：直接设定黑耳伸出程度
    func setIndicatorEarProgressForTest(_ progress: CGFloat) {
        indicatorView.setEarProgress(progress, animated: false, duration: 0)
    }

    /// 供 `--selftest` 使用：不依赖鼠标即可驱动状态机
    func forceState(_ newState: State, animated: Bool) {
        apply(state: newState, animated: animated)
    }

    var windowFrame: CGRect { panel.frame }
    var windowLevel: Int { panel.level.rawValue }
    var isWindowVisible: Bool { panel.isVisible }


    /// 把面板内容离屏渲染成位图。用于 `--selftest` 做真实绘制验证
    /// （不需要屏幕录制权限，因为是进程内把视图层级画进位图）。
    func renderContentBitmap(indicatorOnly: Bool = false) -> NSBitmapImageRep? {
        let view: NSView = indicatorOnly ? indicatorView : container
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }
}
