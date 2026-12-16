import AppKit
import SwiftUI
import LiteStatsCore

/// 外部拖动时只读类型；明确松开才解析 URL。悬浮提示本身不截获鼠标。
struct FileApproach {
    static let legacyFiles = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, legacyFiles]
    static func hasFiles(_ board: NSPasteboard) -> Bool { board.availableType(from: types) != nil }

    // 只有已经结束的会话才是旧数据。类型可能晚于 changeCount 发布，不能缓存阴性结果。
    private var finishedCount: Int?
    private var fileCount: Int?
    mutating func finish(count: Int) {
        finishedCount = count
        fileCount = nil
    }
    mutating func recognize(count: Int, hasFiles: @autoclosure () -> Bool) -> Bool {
        guard count != finishedCount else { return false }
        if count == fileCount { return true }
        guard hasFiles() else { return false }
        fileCount = count
        return true
    }

    enum Phase { case far, hint, receive }
    static func phase(at mouse: CGPoint, layout: PanelLayout) -> Phase {
        guard layout.geometry.screenFrame.insetBy(dx: -1, dy: -1).contains(mouse) else { return .far }
        let dx = abs(mouse.x - layout.geometry.anchorX)
        let dy = layout.geometry.screenTop - mouse.y
        if layout.collapsedFrame.contains(mouse) || (dx <= layout.panelWidth / 2 && dy <= layout.bandHeight + max(88, 88 * layout.contentScale)) { return .receive }
        if dx <= layout.panelWidth / 2 + 100, dy <= layout.bandHeight + 205 { return .hint }
        return .far
    }
}

@MainActor
final class DropHint {
    private var window: NotchPanel?
    func show(_ layout: PanelLayout) {
        guard window == nil else { return }
        let rect = NSRect(x: layout.geometry.anchorX - 90, y: layout.geometry.screenTop - layout.bandHeight - 35, width: 180, height: 30)
        let panel = NotchPanel(frame: rect)
        panel.ignoresMouseEvents = true
        let label = NSTextField(labelWithString: "↑  " + L("tools.approach"))
        label.alignment = .center
        label.textColor = .white
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.frame = NSRect(x: 0, y: 7, width: 180, height: 16)
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.backgroundColor = NSColor.black.cgColor
        panel.contentView?.layer?.cornerRadius = 15
        panel.contentView?.addSubview(label)
        panel.orderFrontRegardless()
        window = panel
    }
    func hide() { window?.orderOut(nil); window = nil }
}

/// 「全部」必须在起拖时读取实时列表，而不是依赖 SwiftUI 上一次渲染时的数组。
enum ShelfSelection {
    case all, selected(Set<UUID>), row(UUID)

    func resolve(in files: [ShelfFile]) -> [ShelfFile] {
        switch self {
        case .all: return files
        case .selected(let ids): return files.filter { ids.contains($0.id) }
        case .row(let id): return files.filter { $0.id == id }
        }
    }
}

struct ExportHandle: NSViewRepresentable {
    let workspace: Workspace
    var selection: ShelfSelection = .all
    var archive = false
    var clip: ClipRecord?
    var click: (() -> Void)?

    func makeNSView(context: Context) -> DragView { DragView(frame: .zero) }
    func updateNSView(_ view: DragView, context: Context) {
        view.workspace = workspace
        view.selection = selection
        view.archive = archive
        view.clip = clip
        view.click = click
    }

    final class DragView: NSView, NSDraggingSource {
        weak var workspace: Workspace?
        var selection: ShelfSelection = .all
        var archive = false
        var clip: ClipRecord?
        var click: (() -> Void)?
        private var start: NSPoint?
        private var payloadIDs = Set<UUID>()
        private var export: DragExport?
        private var lastDrag: NSEvent?
        private var preparing: Task<DragExport, Error>?
        private var published = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let workspace, !workspace.exporting else { return }
            start = event.locationInWindow
            lastDrag = nil
            if archive { prepareArchive(workspace) }
        }

        // 目标（如聊天工具）可能不支持 file promise，必须等到 ZIP 已完整落盘才发布 URL。
        private func prepareArchive(_ workspace: Workspace) {
            let files = selection.resolve(in: workspace.files)
            guard !files.isEmpty else { return }
            workspace.message = nil
            workspace.packaging = true
            workspace.exporting = true
            payloadIDs = Set(files.map(\.id))
            let job = Task.detached(priority: .userInitiated) { try DragExport(files: files, archive: true) }
            preparing = job
            Task { [self] in
                let result = await job.result
                preparing = nil
                workspace.packaging = false
                guard case let .success(batch) = result else {
                    if !job.isCancelled { workspace.message = L("tools.zipError") }
                    workspace.exporting = false
                    start = nil
                    return
                }
                guard !job.isCancelled, start != nil, window?.isVisible == true,
                      NSEvent.pressedMouseButtons & 1 != 0 else {
                    batch.finish(accepted: false)
                    workspace.exporting = false
                    start = nil
                    return
                }
                export = batch
                if let lastDrag { beginFiles(batch, event: lastDrag) }
            }
        }

        private func cancelPreparation() {
            guard archive, start != nil else { return }
            start = nil
            lastDrag = nil
            if let preparing { preparing.cancel() }
            else { export?.finish(accepted: false); export = nil; workspace?.exporting = false }
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { cancelPreparation() }
            super.viewWillMove(toWindow: newWindow)
        }
        override func mouseUp(with event: NSEvent) {
            if archive { cancelPreparation() }
            else if start != nil { click?() }
            start = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard let workspace, let down = start,
                  hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) >= 4 else { return }
            if archive {
                lastDrag = event
                if let export { beginFiles(export, event: event) }
                return
            }
            guard !workspace.exporting else { return }
            if let clip, clip.kind != .files {
                guard let objects = workspace.writers(clip) else { workspace.message = L("tools.missing"); return }
                payloadIDs = []
                begin(objects, event: event)
            } else {
                let refs = clip?.files ?? selection.resolve(in: workspace.files)
                guard let batch = try? DragExport(files: refs) else {
                    start = nil; workspace.message = L("tools.missing"); return
                }
                payloadIDs = clip == nil ? Set(refs.map(\.id)) : []
                beginFiles(batch, event: event)
            }
        }

        private func beginFiles(_ batch: DragExport, event: NSEvent) {
            export = batch
            begin(batch.urls as [NSURL], event: event)
        }

        private func begin(_ writers: [NSPasteboardWriting], event: NSEvent) {
            guard let workspace, !writers.isEmpty else { return }
            start = nil
            lastDrag = nil
            // AppKit 会按源视图可见区域裁剪拖动图。大文件压缩结束时鼠标可能早已离开按钮。
            let point = NSPoint(x: bounds.midX, y: bounds.midY)
            let items = writers.enumerated().map { index, writer in
                let item = NSDraggingItem(pasteboardWriter: writer)
                let icon = (writer as? NSURL)?.path.map { NSWorkspace.shared.icon(forFile: $0) }
                    ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
                let size = min(32, bounds.height, bounds.width)
                let shift = CGFloat(min(index, 4)) * 2
                item.setDraggingFrame(CGRect(x: point.x - size / 2 + shift, y: point.y - size / 2,
                                             width: size, height: size), contents: icon)
                return item
            }
            workspace.exporting = true
            workspace.message = nil
            published = export == nil
            let session = beginDraggingSession(with: items, event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = true
            if items.count > 1 { session.draggingFormation = .stack }
        }

        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            guard let export else { return }
            let actual = Workspace.fileURLs(session.draggingPasteboard)
            published = export.matches(actual)
            Trace.log("drag requested=\(payloadIDs.count) urls=\(export.urls.count) published=\(actual.count) complete=\(published)")
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .generic] : []
        }
        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            let accepted = !operation.intersection([.copy, .move, .link, .generic]).isEmpty
            export?.finish(accepted: accepted)
            export = nil
            workspace?.completeExport(ids: payloadIDs, operation: published ? operation : [])
            if accepted && !published { workspace?.message = L("tools.partial") }
            payloadIDs.removeAll()
        }
    }
}
