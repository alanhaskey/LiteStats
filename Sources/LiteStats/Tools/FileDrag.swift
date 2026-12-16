import AppKit
import SwiftUI
import LiteStatsCore

/// 外部拖动时只读类型；明确松开才解析 URL。悬浮提示本身不截获鼠标。
struct FileApproach {
    enum Phase { case far, hint, receive }
    static func phase(at mouse: CGPoint, layout: PanelLayout) -> Phase {
        guard layout.geometry.screenFrame.insetBy(dx: -1, dy: -1).contains(mouse) else { return .far }
        let dx = abs(mouse.x - layout.geometry.anchorX)
        let dy = layout.geometry.screenTop - mouse.y
        if layout.collapsedFrame.contains(mouse) || (dx <= layout.panelWidth / 2 && dy <= layout.bandHeight + 68 * layout.contentScale) { return .receive }
        if dx <= layout.panelWidth / 2 + 75, dy <= layout.bandHeight + 160 { return .hint }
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

/// SwiftUI onDrag 不报告目标是否接收。用原生拖放会话，只在 endedAt 的成功回调释放引用。
struct ExportHandle: NSViewRepresentable {
    let workspace: Workspace
    var files: [ShelfFile] = []
    var clip: ClipRecord?
    var click: (() -> Void)?

    func makeNSView(context: Context) -> DragView { DragView(frame: .zero) }
    func updateNSView(_ view: DragView, context: Context) {
        view.workspace = workspace
        view.files = files
        view.clip = clip
        view.click = click
    }

    final class DragView: NSView, NSDraggingSource {
        weak var workspace: Workspace?
        var files: [ShelfFile] = []
        var clip: ClipRecord?
        var click: (() -> Void)?
        private var start: NSPoint?
        private var payloadIDs = Set<UUID>()
        private var export: DragExport?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
        override func mouseUp(with event: NSEvent) {
            if start != nil { click?() }
            start = nil
        }
        override func mouseDragged(with event: NSEvent) {
            guard let workspace, let down = start, !workspace.exporting,
                  hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) >= 4 else { return }
            start = nil
            let writers: [NSPasteboardWriting]
            if let clip, clip.kind != .files {
                guard let objects = workspace.writers(clip) else { workspace.message = L("tools.missing"); return }
                writers = objects
                payloadIDs = []
            } else {
                let references = clip?.files ?? files
                guard let batch = try? DragExport(files: references) else { workspace.message = L("tools.missing"); return }
                export = batch
                writers = batch.urls.map { $0 as NSURL }
                payloadIDs = clip == nil ? Set(references.map(\.id)) : []
            }
            guard !writers.isEmpty else { return }
            let point = convert(event.locationInWindow, from: nil)
            let items = writers.enumerated().map { index, writer in
                let item = NSDraggingItem(pasteboardWriter: writer)
                let icon = (writer as? NSURL)?.path.map { NSWorkspace.shared.icon(forFile: $0) }
                    ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
                let delta = CGFloat(min(index, 4)) * 3
                item.setDraggingFrame(CGRect(x: point.x - 16 + delta, y: point.y - 16 - delta, width: 32, height: 32), contents: icon)
                return item
            }
            workspace.exporting = true
            beginDraggingSession(with: items, event: event, source: self).animatesToStartingPositionsOnCancelOrFail = true
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .generic] : []
        }
        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            export?.finish(accepted: !operation.isEmpty)
            export = nil
            workspace?.completeExport(ids: payloadIDs, operation: operation)
            payloadIDs.removeAll()
        }
    }
}
