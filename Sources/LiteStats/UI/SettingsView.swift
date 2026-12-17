import AppKit
import Combine
import LiteStatsCore
import SwiftUI


/// 设置界面。只在窗口打开时存在，关闭即释放（不影响常驻开销）。
struct SettingsView: View {
    @Bindable var preferences: Preferences
    let service: MonitorService
    var workspace: Workspace? = nil
    /// 打开历史统计窗口（由 AppDelegate 提供）
    let onOpenHistory: () -> Void

    @State private var launchNote: String = ""
    /// 自身开销文案（还没测出来时显示"测量中…"）
    @State private var costText: String = ""
    private var costDisplay: String { costText.isEmpty ? L("settings.measuring") : costText }
    @State private var lastCPU: Double = 0
    @State private var lastSampleTime = Date()

    private let costTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private let expandedChoices: [Double] = [0.5, 1, 2, 5]
    private let collapsedChoices: [Double] = [1, 2, 5, 10]

    static let size = CGSize(width: 790, height: 628)
    enum Page: String, CaseIterable {
        case general = "section.general", notch = "settings.notch", tools = "tools.title"
        case monitoring = "settings.monitor", ai = "settings.ai", about = "section.about"
        var icon: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .notch: "macbook"
            case .tools: "square.grid.2x2"
            case .monitoring: "chart.xyaxis.line"
            case .ai: "sparkles"
            case .about: "info.circle"
            }
        }
    }
    @State private var page: Page = .notch

    var body: some View {
        let _ = Localization.shared.resolved
        WindowShell(title: L("settings.title")) {
            ForEach(Page.allCases, id: \.self) { option in
                if option != .tools || workspace != nil {
                    WindowNavItem(icon: option.icon, label: L(option.rawValue), selected: option == page) { page = option }
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                Text(L(page.rawValue)).font(.system(size: 20, weight: .semibold)).padding(.horizontal, 26)
                    .frame(height: 70).padding(.top, 11)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch page {
                        case .general: generalSection; languageSection
                        case .notch: indicatorSection; displaySection
                        case .tools: if let workspace { toolSettings(workspace) }
                        case .monitoring: samplingSection; historySection
                        case .ai: AISettingsView()
                        case .about: aboutSection
                        }
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                }.id(page)
            }
            .font(.system(size: 14)).toggleStyle(.switch).controlSize(.regular)
        }
        .onAppear {
            launchNote = LaunchAtLogin.isEnabled ? L("settings.enabled") : L("settings.disabled")
        }
    }

    @ViewBuilder private func toolSettings(_ workspace: Workspace) -> some View {
        PreferenceCard(L("tools.shelf")) {
            PreferenceRow(L("tools.shelf")) {
                Toggle(L("tools.shelf"), isOn: Binding(get: { workspace.shelfEnabled }, set: { workspace.shelfEnabled = $0 })).labelsHidden()
            }
            Divider()
            PreferenceRow(L("tools.screenshots")) {
                Toggle(L("tools.screenshots"), isOn: Binding(get: { workspace.screenshotsEnabled }, set: { workspace.screenshotsEnabled = $0 })).labelsHidden()
            }.disabled(!workspace.available || !workspace.shelfEnabled)
        }
        PreferenceCard(L("tools.clipboard")) {
            PreferenceRow(L("tools.clipboard")) {
                Toggle(L("tools.clipboard"), isOn: Binding(get: { workspace.recording }, set: { workspace.setRecording($0) })).labelsHidden()
            }.disabled(!workspace.available)
            Text(L("tools.consent")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 常驻指示条

    @State private var notchScreen = ScreenGeometry.resolve()

    private var indicatorSection: some View {
        let layout = notchScreen.map { AppDelegate.standardLayout(geometry: $0, preferences: preferences) }
        return PreferenceCard(L("section.indicators")) {
            NotchPreview(left: preferences.leftIndicator, right: preferences.rightIndicator, earWidth: CGFloat(preferences.earWidth), layout: layout)
                .frame(height: 66).accessibilityLabel(L("settings.previewTitle"))
            PreferenceRow(L("settings.leftMetric")) {
                Picker(L("settings.leftMetric"), selection: $preferences.leftIndicator) {
                    ForEach(IndicatorMetric.allCases) { metric in Text(metric.title).tag(metric) }
                }.labelsHidden().frame(width: 196)
            }
            Divider()
            PreferenceRow(L("settings.rightMetric")) {
                Picker(L("settings.rightMetric"), selection: $preferences.rightIndicator) {
                    ForEach(IndicatorMetric.allCases) { metric in Text(metric.title).tag(metric) }
                }.labelsHidden().frame(width: 196)
            }
            Divider()
            HStack {
                Text(L("settings.earWidth")).fixedSize()
                Slider(value: Binding(get: { preferences.earWidth }, set: { preferences.earWidth = ($0 / 4).rounded() * 4 }), in: 56...160)
                Text("\(Int(preferences.earWidth)) pt")
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
            }
            if let layout, !layout.usesSlot {
                Divider()
                PreferenceRow(L("settings.earHeight")) {
                    Text("\(layout.earPixels) px").monospacedDigit()
                    Stepper(L("settings.earHeight"), value: Binding(get: { layout.earPixels }, set: {
                        preferences.earHeightAdjustment = $0 - layout.automaticEarPixels
                    }), in: layout.earPixelRange).labelsHidden()
                    Button { preferences.earHeightAdjustment = 0 } label: { Image(systemName: "arrow.counterclockwise") }
                        .help(L("settings.resetEarHeight")).buttonStyle(.borderless)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            notchScreen = ScreenGeometry.resolve(previous: notchScreen)
        }
    }

    // MARK: - 语言

    private var languageSection: some View {
        PreferenceCard(L("section.language")) {
            PreferenceRow(L("settings.language")) {
                Picker(L("settings.language"), selection: $preferences.language) {
                    ForEach(AppLanguage.allCases) { language in Text(language.title).tag(language) }
                }.labelsHidden().frame(width: 196)
            }
        }
    }

    // MARK: - 显示位置

    private var displaySection: some View {
        PreferenceCard(L("section.display")) {
            HStack(spacing: 10) {
                Text(L("settings.panelScale")).fixedSize()
                Slider(value: $preferences.panelScale, in: Preferences.scaleRange)
                    .accessibilityLabel(L("settings.panelScale"))
                Text("\(Int((preferences.panelScale * 100).rounded()))%")
                    .monospacedDigit().frame(width: 46, alignment: .trailing)
                Button { preferences.panelScale = 1 } label: { Image(systemName: "arrow.counterclockwise") }
                    .help(L("settings.resetScale")).buttonStyle(.borderless)
            }
            Divider()
            PreferenceRow(L("settings.showOn")) {
                Picker(L("settings.showOn"), selection: $preferences.displayMode) {
                    ForEach(DisplayMode.allCases) { mode in Text(mode.title).tag(mode) }
                }.labelsHidden().frame(width: 196)
            }
            .onChange(of: preferences.displayMode) { _, mode in
                // 切到"指定屏幕"但还没选过：默认选第一块，避免出现空选择
                if mode == .specific, preferences.specificDisplayID == 0,
                   let first = Self.availableScreens.first {
                    selectSpecific(first.id)
                }
            }
            if preferences.displayMode == .specific {
                PreferenceRow(L("settings.screen")) {
                    Picker(L("settings.screen"), selection: specificDisplayBinding) {
                        ForEach(Self.availableScreens, id: \.id) { screen in Text(screen.label).tag(screen.id) }
                    }.labelsHidden().frame(width: 196)
                }
            }
        }
    }

    private struct ScreenOption: Identifiable, Hashable {
        let id: UInt32
        let label: String
    }

    private static var availableScreens: [ScreenOption] {
        NSScreen.screens.map { screen in
            let id = ScreenGeometry.displayID(of: screen)
            var marks: [String] = []
            if screen == NSScreen.main { marks.append(L("display.mainMark")) }
            marks.append(Localization.shared.t(ScreenGeometry.detectNotch(of: screen) != nil ? "display.notchMark" : "display.noNotchMark"))
            return ScreenOption(id: id, label: "\(screen.localizedName)（\(marks.joined(separator: "·"))）")
        }
    }

    private var specificDisplayBinding: Binding<UInt32> {
        Binding(get: { preferences.specificDisplayID },
                set: { selectSpecific($0) })
    }

    private func selectSpecific(_ id: UInt32) {
        preferences.specificDisplayID = id
        preferences.specificDisplayName = NSScreen.screens
            .first { ScreenGeometry.displayID(of: $0) == id }?.localizedName ?? ""
    }

    // MARK: - 采样

    private var samplingSection: some View {
        PreferenceCard(L("section.sampling")) {
            PreferenceRow(L("settings.expandedInterval")) {
                Picker(L("settings.expandedInterval"), selection: $preferences.expandedInterval) {
                    ForEach(expandedChoices, id: \.self) { value in Text(intervalTitle(value)).tag(value) }
                }.labelsHidden().frame(width: 196)
            }
            Divider()
            PreferenceRow(L("settings.collapsedInterval")) {
                Picker(L("settings.collapsedInterval"), selection: $preferences.collapsedInterval) {
                    ForEach(collapsedChoices, id: \.self) { value in Text(intervalTitle(value)).tag(value) }
                }.labelsHidden().frame(width: 196)
            }
        }
    }

    private func intervalTitle(_ value: Double) -> String {
        value < 1 ? L("interval.secondsFloat", value) : L("interval.secondsInt", Int(value))
    }

    // MARK: - 通用

    private var generalSection: some View {
        PreferenceCard(L("settings.startup")) {
            PreferenceRow(L("settings.menuBarIcon")) {
                Toggle(L("settings.menuBarIcon"), isOn: $preferences.showMenuBarItem).labelsHidden()
            }
            Divider()
            PreferenceRow(L("settings.launchAtLogin")) {
                Toggle(L("settings.launchAtLogin"), isOn: $preferences.launchAtLogin).labelsHidden()
            }.onChange(of: preferences.launchAtLogin) { _, newValue in
                launchNote = LaunchAtLogin.set(enabled: newValue)
            }
            if !launchNote.isEmpty {
                Text(launchNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 历史统计

    private var historySection: some View {
        PreferenceCard(L("section.history")) {
            HStack {
                Text(L("settings.historyNote"))
                Spacer()
                Button(L("settings.openHistory")) { onOpenHistory() }
            }
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        PreferenceCard(L("section.about")) {
            HStack(spacing: 15) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                Text(Self.version).font(.title2.weight(.semibold))
            }
            Divider()
            PreferenceRow(L("settings.cost")) { Text(costDisplay).foregroundStyle(.secondary).monospacedDigit() }
                .onAppear { lastCPU = SelfBenchmark.cpuSecondsAndRSS().cpu; lastSampleTime = Date() }
                .onReceive(costTimer) { _ in updateCost() }
            Divider()
            HStack {
                Button(L("settings.quit")) { NSApp.terminate(nil) }
                Spacer()
            }
        }
    }

    private static var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.2.0"
        return "LiteStats \(short)"
    }

    private func updateCost() {
        let usage = SelfBenchmark.cpuSecondsAndRSS()
        let now = Date()
        let wall = now.timeIntervalSince(lastSampleTime)
        let cpuDelta = max(0, usage.cpu - lastCPU)
        lastCPU = usage.cpu
        lastSampleTime = now
        let percent = wall > 0 ? cpuDelta / wall * 100 : 0
        costText = L("settings.costValue", percent,
                       Double(SelfBenchmark.physicalFootprint()) / 1_048_576)
    }
}

/// 刘海两侧指示条的示意图（用真实刘海宽度按比例画，两侧黑耳等长、内容居中）
private struct NotchPreview: View {
    let left: IndicatorMetric
    let right: IndicatorMetric
    let earWidth: CGFloat
    let layout: PanelLayout?

    var body: some View {
        GeometryReader { geo in
            let notchWidth = layout?.geometry.notchRect.width ?? 220
            let physical = layout.flatMap { $0.usesSlot ? nil : $0 }
            let earHeight: CGFloat = physical.map { 28 * $0.indicatorHeight / $0.bandHeight } ?? 28
            let notchHeight: CGFloat = physical.map { 28 * $0.geometry.notchRect.height / $0.bandHeight } ?? 28
            let leftEar: CGFloat = left.needsEar ? earWidth : 0
            let rightEar: CGFloat = right.needsEar ? earWidth : 0
            let total = notchWidth + leftEar + rightEar
            let scale = min(1, geo.size.width / max(total, 1))

            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.24, green: 0.48, blue: 0.76), Color(red: 0.47, green: 0.47, blue: 0.84), Color(red: 0.75, green: 0.60, blue: 0.84)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Rectangle().fill(.white.opacity(0.16)).frame(height: 28)
                HStack(alignment: .top, spacing: 0) {
                    earView(metric: left, width: leftEar * scale, isLeft: true).frame(height: earHeight)
                    Rectangle()
                        .fill(.black)
                        .frame(width: notchWidth * scale,
                               height: left.needsEar && right.needsEar ? max(earHeight, notchHeight) : notchHeight)
                    earView(metric: right, width: rightEar * scale, isLeft: false).frame(height: earHeight)
                }.frame(height: 28, alignment: .top)
            }.clipShape(RoundedRectangle(cornerRadius: 9))
        }
    }

    @ViewBuilder
    private func earView(metric: IndicatorMetric, width: CGFloat, isLeft: Bool) -> some View {
        ZStack {
            UnevenRoundedRectangle(
                bottomLeadingRadius: isLeft ? 5 : 0,
                bottomTrailingRadius: isLeft ? 0 : 5,
                style: .continuous)
                .fill(.black)
            if width > 20 {
                Label(shortLabel(metric), systemImage: metric.symbolName)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .frame(width: max(0, width))
    }

    private func shortLabel(_ metric: IndicatorMetric) -> String {
        switch metric {
        case .none: return ""
        case .cpu: return "CPU"
        case .memory: return "MEM"
        case .gpu: return "GPU"
        case .network: return "↓↑"
        case .disk: return "DSK"
        case .temperature: return "℃"
        case .fan: return "FAN"
        }
    }
}
