import AppKit
import LiteStatsCore
import SwiftUI
import UniformTypeIdentifiers

struct ToolsView: View {
    let service: MonitorService
    let presentation: PanelPresentation
    let workspace: Workspace

    var body: some View {
        let _ = Localization.shared.resolved
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                tab(.monitor, "waveform.path.ecg", L("tools.monitor"))
                if workspace.shelfEnabled {
                    tab(.shelf, "tray", L("tools.shelf"))
                }
                tab(.clipboard, "doc.on.clipboard", L("tools.clipboard"))
                tab(.fans, "fanblades", L("tools.fans"))
                Spacer(minLength: 0)
                Button { presentation.isPinned.toggle() } label: {
                    Image(systemName: presentation.isPinned ? "pin.fill" : "pin").frame(width: 22, height: 24)
                        .foregroundStyle(presentation.isPinned ? Color.teal : Color.secondary)
                }.help(L("tools.pin"))
            }.font(.system(size: 11, weight: .medium)).buttonStyle(.plain)
                .padding(.horizontal, 14).padding(.top, 8).frame(height: Theme.toolsHeight)
            Group {
                switch presentation.page {
                case .monitor: MetricsContent(service: service)
                case .shelf: ShelfView(workspace: workspace, receiving: presentation.receiving)
                case .clipboard: ClipboardView(workspace: workspace)
                case .fans: FanPlanView(service: service, session: workspace.fanSession)
                }
            }.frame(width: Theme.panelWidth, height: presentation.page == .monitor ? Theme.monitorHeight(rows: AIMonitor.shared.visible.count) : Theme.bodyHeight)
        }.frame(width: Theme.panelWidth).foregroundStyle(.white)
        .onChange(of: workspace.shelfEnabled) { _, enabled in
            if !enabled, presentation.page == .shelf { presentation.page = .monitor }
        }
    }

    private func tab(_ page: PanelPresentation.Page, _ icon: String, _ title: String) -> some View {
        let active = page == presentation.page
        return Button {
            workspace.message = nil
            presentation.page = page
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 26)
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.57))
                .background(active ? Color.white.opacity(0.14) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .help(title).accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct ShelfView: View {
    let workspace: Workspace
    let receiving: Bool
    @State private var selected = Set<UUID>()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if receiving || workspace.files.isEmpty {
                VStack(spacing: 11) {
                    Image(systemName: receiving ? "arrow.down.to.line.compact" : "tray.and.arrow.down")
                        .font(.system(size: 32, weight: .light)).foregroundStyle(Color.teal)
                    Text(L(receiving ? "tools.release" : "tools.drop")).font(.headline)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.teal.opacity(receiving ? 0.16 : 0.045), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.teal.opacity(receiving ? 1 : 0.4),
                                                                      style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
            } else {
                let selection: ShelfSelection = selected.isEmpty ? .all : .selected(selected)
                HStack {
                    Text(L("tools.files", workspace.files.count)).foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.forward.square")
                        Text(L(selected.isEmpty ? "tools.dragAll" : "tools.dragSelected"))
                    }.foregroundStyle(Color.teal).padding(.horizontal, 6).frame(height: 23)
                        .overlay(ExportHandle(workspace: workspace, selection: selection))
                    HStack(spacing: 4) {
                        Image(systemName: "doc.zipper")
                        Text(L(workspace.packaging ? "tools.zipping" : "tools.dragZip"))
                    }.foregroundStyle(Color.teal).padding(.horizontal, 4).frame(height: 23)
                        .overlay(ExportHandle(workspace: workspace, selection: selection, archive: true))
                    Button(L(selected.isEmpty ? "tools.clear" : "tools.remove")) {
                        workspace.remove(Set(selection.resolve(in: workspace.files).map(\.id)))
                    }.foregroundStyle(Color.red)
                }.font(.system(size: 11))
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(workspace.files) { file in
                            let url = file.resolve()
                            let chosen = selected.contains(file.id)
                            HStack(spacing: 9) {
                                Button {
                                    if chosen { selected.remove(file.id) } else { selected.insert(file.id) }
                                } label: { Image(systemName: chosen ? "checkmark.circle.fill" : "circle").foregroundStyle(chosen ? Color.teal : .secondary) }
                                HStack(spacing: 8) {
                                    if let url { MediaThumbnail(url: url) }
                                    else { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(url?.lastPathComponent ?? file.name).lineLimit(1).truncationMode(.middle)
                                        Text(url == nil ? L("tools.missing") : URL(fileURLWithPath: file.path).deletingLastPathComponent().lastPathComponent)
                                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer(minLength: 0)
                                }.overlay(ExportHandle(workspace: workspace, selection: chosen ? selection : .row(file.id)))
                                    .help(url == nil ? L("tools.missing") : file.path)
                                Button { if let source = file.originalURL() ?? url { NSWorkspace.shared.activateFileViewerSelecting([source]) } } label: {
                                    Image(systemName: "magnifyingglass")
                                }.disabled(url == nil).help(L("tools.reveal"))
                                Button { workspace.remove([file.id]) } label: { Image(systemName: "xmark") }.help(L("tools.remove"))
                            }.padding(.horizontal, 9).frame(height: 43)
                                .background(Color.white.opacity(chosen ? 0.13 : 0.065), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            if let message = workspace.message { Text(message).font(.caption).lineLimit(2).foregroundStyle(.orange) }
        }.font(.system(size: 12)).buttonStyle(.plain).padding(15)
            .onChange(of: workspace.files.map(\.id)) { _, ids in selected.formIntersection(ids) }
    }
}

struct ClipboardView: View {
    let workspace: Workspace
    @State private var search = ""
    @State private var favorites = false
    @State private var confirming = false

    private var matches: [ClipRecord] {
        let records = workspace.clips.filter { item in
            (!favorites || item.favorite) && (search.isEmpty || item.preview.localizedCaseInsensitiveContains(search)
                || L("tools.kind." + item.kind.rawValue).localizedCaseInsensitiveContains(search))
        }
        return records.filter(\.favorite) + records.filter { !$0.favorite }
    }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                TextField(L("tools.search"), text: $search).textFieldStyle(.roundedBorder)
                Button { favorites.toggle() } label: {
                    Image(systemName: favorites ? "star.fill" : "star").foregroundStyle(favorites ? Color.yellow : .secondary)
                }.help(L("tools.favorites"))
                Button { confirming.toggle() } label: { Image(systemName: "trash") }
                    .disabled(workspace.clips.isEmpty).help(L("tools.clear"))
            }
            if !workspace.clipboardConfigured {
                VStack(spacing: 12) {
                    Image(systemName: "doc.on.clipboard").font(.title).foregroundStyle(.teal)
                    Text(L("tools.consent")).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Button(L("tools.start")) { workspace.setRecording(true) }
                        .buttonStyle(.borderedProminent).disabled(!workspace.available)
                }.padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if confirming {
                VStack(spacing: 14) {
                    Text(L("tools.clearQuestion")).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    HStack(spacing: 14) {
                        Button(L("history.cancel")) { confirming = false }
                        Button(L("tools.keepFavorites")) { workspace.clearClips(keepFavorites: true); confirming = false }
                        Button(L("tools.clearAll")) { workspace.clearClips(keepFavorites: false); confirming = false }.foregroundStyle(.red)
                    }
                }.padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if matches.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.on.clipboard").font(.title).foregroundStyle(.teal)
                    Text(L(workspace.clips.isEmpty ? (workspace.recording ? "tools.wait" : "tools.off") : "tools.noResults"))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(matches) { item in ClipRow(workspace: workspace, item: item) }
                    }
                }
            }
            if let message = workspace.message {
                Text(message).font(.caption).foregroundStyle(.teal).lineLimit(2)
            }
        }.font(.system(size: 12)).buttonStyle(.plain).padding(15)
    }
}

private struct ClipRow: View {
    let workspace: Workspace
    let item: ClipRecord

    private var isImageFile: Bool {
        guard item.files.count == 1, let name = item.files.first?.name else { return false }
        return UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true
    }

    private func copy() {
        let imageOnly = isImageFile && NSEvent.modifierFlags.contains(.option)
        guard workspace.copy(item, imageOnly: imageOnly) else { return }
        (NSApp.keyWindow as? NotchPanel)?.endClipboardEditing()
    }

    private var icon: String {
        switch item.kind {
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .files: isImageFile ? "photo" : "folder"
        case .image: "photo"
        case .text: "text.alignleft"
        }
    }
    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                if let url = workspace.previewURL(item) { MediaThumbnail(url: url, storedImage: item.kind == .image) }
                else { Image(systemName: icon).foregroundStyle(.teal).frame(width: 32) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.kind == .image ? Fmt.bytes(UInt64(item.size)) : item.preview)
                        .lineLimit(1).truncationMode(.middle).font(.system(size: 12, design: item.kind == .code ? .monospaced : .default))
                    Text(L("tools.kind." + item.kind.rawValue) + "   ·   " + item.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }.overlay(ExportHandle(workspace: workspace, clip: item, click: copy))
                .accessibilityAction { copy() }
                .help(isImageFile ? L("tools.copyImageHelp") : L("tools.kind." + item.kind.rawValue))
            if item.kind == .files && workspace.shelfEnabled {
                Button {
                    let urls = item.files.compactMap { $0.resolve() }
                    if urls.count == item.files.count, workspace.stage(urls) { workspace.message = L("tools.staged") }
                    else { workspace.message = L("tools.missing") }
                } label: { Image(systemName: "tray.and.arrow.down") }.help(L("tools.shelf"))
            }
            Button { workspace.favorite(item.id) } label: {
                Image(systemName: item.favorite ? "star.fill" : "star").foregroundStyle(item.favorite ? .yellow : Color.secondary)
            }.help(L("tools.favorites"))
            Button { workspace.forget(item.id) } label: { Image(systemName: "xmark") }.help(L("tools.remove"))
        }.padding(.horizontal, 9).frame(height: 43)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

    }
}
