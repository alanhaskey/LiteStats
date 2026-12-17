import AppKit
import SwiftUI
import LiteStatsCore

/// 无头自检：验证屏幕几何、窗口不变式、命中判定、真实绘制、以及传感器数值。
///
/// 用法：`LiteStats --selftest [--dump-render <path.png>]`
/// 需要屏幕录制权限才能截图，但**本自检不需要**：绘制验证是进程内把视图层级渲染成位图。
@MainActor
enum SelfTest {
    private static var checkCount = 0
    private static var failures: [String] = []

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        checkCount += 1
        print("\(ok ? "PASS" : "FAIL") | \(name)\(detail.isEmpty ? "" : " | \(detail)")")
        if !ok { failures.append(name) }
    }

    private static func info(_ text: String) {
        print("     · \(text)")
    }

    private static func rect(_ r: CGRect) -> String {
        String(format: "(%.0f, %.0f, %.0f×%.0f)", r.minX, r.minY, r.width, r.height)
    }

    private static func nearlyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    static func run() -> Never {
        print("=== LiteStats 自检 ===")

        // MARK: 1. 屏幕几何

        guard let geometry = ScreenGeometry.resolve() else {
            print("FAIL | 无法解析屏幕几何")
            exit(2)
        }
        info("屏幕 frame=\(rect(geometry.screenFrame)) visible=\(rect(geometry.visibleFrame)) scale=\(geometry.backingScale)")
        info("菜单栏高度=\(geometry.menuBarHeight)")
        info("缺口矩形=\(rect(geometry.notchRect))（\(geometry.hasPhysicalNotch ? "物理刘海" : "合成缺口")）屏幕=\(geometry.name)")
        check("拿到有效屏幕", geometry.screenFrame.width > 100 && geometry.screenFrame.height > 100)
        check("菜单栏/刘海高度 > 0", geometry.menuBarHeight > 0, "\(geometry.menuBarHeight)")

        // 自检用的偏好（独立 suite，不碰用户真实设置）
        let slotDefaults = UserDefaults(suiteName: "litestats-selftest-slot") ?? .standard
        slotDefaults.removePersistentDomain(forName: "litestats-selftest-slot")
        let prefs = Preferences(defaults: slotDefaults)
        prefs.leftIndicator = .cpu
        prefs.rightIndicator = .temperature

        let layout = AppDelegate.standardLayout(geometry: geometry)
        info("收起 frame=\(rect(layout.collapsedFrame))")
        info("展开 frame=\(rect(layout.expandedFrame))")
        info("岛颈 rect(窗口内)=\(rect(layout.tabRect)) 面板体=\(rect(layout.bodyRect))")

        // MARK: 2. 布局不变式

        check("展开 frame 完整包含收起 frame", layout.expandedFrame.contains(layout.collapsedFrame))
        check("两态水平居中对齐", abs(layout.collapsedFrame.midX - layout.expandedFrame.midX) < 0.5)
        check("面板体以刘海为水平居中",
              abs(layout.bodyRect.midX - (geometry.anchorX - layout.expandedFrame.minX)) < 0.5,
              "面板体中轴 \(layout.bodyRect.midX) vs 刘海中心 \(geometry.anchorX - layout.expandedFrame.minX)")
        check("面板体不超出窗口", layout.bodyRect.width <= layout.expandedFrame.width + 0.5)
        check("窗口高度 == 岛颈 + 面板体",
              abs(layout.windowSize.height - layout.bodyRect.maxY) < 0.5,
              "窗口 \(layout.windowSize.height) vs 内容 \(layout.bodyRect.maxY)")

        do {
            let notch = geometry.notchRect
            check("展开 frame 顶边贴屏幕顶部", abs(layout.expandedFrame.maxY - geometry.screenTop) < 0.5)
            // 菜单栏带（本机 39pt）比物理刘海（38pt）高 1pt 属正常：岛颈要一直画到菜单栏底边，
            // 才能和下方的面板体无缝相接，否则中间会出现 1pt 缝隙。
            check("收起 frame 高度 ≈ 刘海高度（差 ≤2pt）",
                  abs(layout.collapsedFrame.height - notch.height) <= 2,
                  "\(layout.collapsedFrame.height) vs 刘海 \(notch.height)")
            check("收起 frame 底边与菜单栏底边对齐",
                  abs(layout.collapsedFrame.minY - geometry.visibleFrame.maxY) < 0.5,
                  "\(layout.collapsedFrame.minY) vs \(geometry.visibleFrame.maxY)")
            check("收起窗口保留左右余量",
                  layout.collapsedFrame.width > notch.width,
                  "热区 \(layout.collapsedFrame.width) vs 刘海 \(notch.width)")
            check("岛颈完全覆盖刘海宽度", layout.tabRect.width >= notch.width,
                  "岛颈 \(layout.tabRect.width) vs 刘海 \(notch.width)")
        }

        // MARK: 2b. 无刘海屏的"合成缺口"（外接屏 / 非刘海机型走这条）

        let wide = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let synthetic = ScreenGeometry.syntheticSlot(screenFrame: wide, menuBarHeight: 39)
        check("圆槽：水平居中", abs(synthetic.midX - wide.midX) < 0.5, rect(synthetic))
        check("圆槽：整颗落在菜单栏带内",
              synthetic.minY >= wide.maxY - 39 - 0.5 && synthetic.maxY <= wide.maxY + 0.5,
              rect(synthetic))
        check("圆槽：高度适中（不占满菜单栏、也不至于看不见）",
              synthetic.height >= 18 && synthetic.height <= 39 - 4, "\(synthetic.height)")
        check("圆槽：是胶囊比例（圆角 = 半高）", abs(synthetic.height - 26) < 6, "\(synthetic.height)")
        let narrow = ScreenGeometry.syntheticSlot(screenFrame: CGRect(x: 0, y: 0, width: 600, height: 800),
                                                  menuBarHeight: 24)
        check("圆槽：窄屏有最小宽度兜底", narrow.width >= 90, "\(narrow.width)")

        // 圆槽宽度规则：中间是表情，两侧各按"黑耳长度"展开
        func slotWidth(left: IndicatorMetric, right: IndicatorMetric, earWidth: CGFloat) -> CGFloat {
            let prefs = Preferences(defaults: UserDefaults(suiteName: "litestats-selftest-slotwidth") ?? .standard)
            prefs.leftIndicator = left
            prefs.rightIndicator = right
            prefs.earWidth = Double(earWidth)
            let geo = ScreenGeometry(displayID: 99, name: "合成屏",
                                     screenFrame: wide, visibleFrame: wide,
                                     menuBarHeight: 38,
                                     notchRect: ScreenGeometry.syntheticSlot(screenFrame: wide, menuBarHeight: 38),
                                     hasPhysicalNotch: false, backingScale: 2)
            return AppDelegate.standardLayout(geometry: geo, preferences: prefs).slotRect.width
        }
        let slotNone = slotWidth(left: .none, right: .none, earWidth: 88)
        let slotLeft = slotWidth(left: .cpu, right: .none, earWidth: 88)
        let slotBoth = slotWidth(left: .cpu, right: .temperature, earWidth: 88)
        let slotBothWide = slotWidth(left: .cpu, right: .temperature, earWidth: 140)
        info("圆槽宽度：无指标 \(Int(slotNone)) / 仅左 \(Int(slotLeft)) / 左右都有 \(Int(slotBoth)) / 黑耳 140pt 时 \(Int(slotBothWide))")
        check("圆槽：两边都没指标时只剩表情那点宽度", slotNone < 40, "\(Int(slotNone))")
        check("圆槽：只有左侧指标时 = 表情 + 一个黑耳长度",
              abs(slotLeft - (slotNone + 88)) < 0.5, "\(Int(slotLeft))")
        check("圆槽：左右都有 = 表情 + 两个黑耳长度",
              abs(slotBoth - (slotNone + 176)) < 0.5, "\(Int(slotBoth))")
        check("圆槽：黑耳长度设置会改变圆槽长度（140 > 88）",
              slotBothWide - slotBoth > 100, "\(Int(slotBothWide)) vs \(Int(slotBoth))")
        let allGeometries = ScreenGeometry.all()
        check("每块屏幕都能算出几何", allGeometries.count == NSScreen.screens.count,
              "\(allGeometries.count) vs \(NSScreen.screens.count)")
        check("每块屏幕都有可用的缺口矩形",
              allGeometries.allSatisfy { $0.notchRect.width > 40 && $0.notchRect.height > 10 })
        info("屏幕几何：" + allGeometries.map {
            "\($0.name)[\($0.hasPhysicalNotch ? "刘海" : "合成") \(Int($0.notchRect.width))×\(Int($0.notchRect.height))]"
        }.joined(separator: " "))

        // MARK: 2c. 多语言

        let table = Localization.table
        let missingTranslation = table.filter { $0.value.zh.isEmpty || $0.value.en.isEmpty }.keys
        check("文案表两种语言都齐全（\(table.count) 条）", missingTranslation.isEmpty,
              "\(missingTranslation.sorted().prefix(5))")
        check("文案表没有把中文直接当英文用",
              table.filter { $0.value.zh == $0.value.en }.count <= 6,
              "相同条目 \(table.filter { $0.value.zh == $0.value.en }.count) 条（CPU 等专有名词允许相同）")
        let sample = ["menu.history", "settings.language", "history.today"]
        check("抽样：中英文案确实不同",
              sample.allSatisfy { LanguageStore.shared.current == .chinese
                  ? Localization.text($0, language: .chinese) != Localization.text($0, language: .english)
                  : true },
              sample.map { Localization.text($0, language: .english) }.joined(separator: " / "))
        // 系统语言判断
        check("系统语言解析：zh-Hans → 中文", AppLanguage.resolveSystem(["zh-Hans-CN"]) == .chinese)
        check("系统语言解析：en-US → 英文", AppLanguage.resolveSystem(["en-US"]) == .english)
        check("系统语言解析：空列表兜底英文", AppLanguage.resolveSystem([]) == .english)
        // 日期跟随语言
        if let d = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 10)) {
            let zh = HistoryChartData.tooltipTitle(label: "10", date: d, isSingleDay: false, language: .chinese)
            let en = HistoryChartData.tooltipTitle(label: "10", date: d, isSingleDay: false, language: .english)
            info("同一日期：中文=\(zh) 英文=\(en)")
            check("日期文案跟随语言", zh.contains("10") && en.count >= 6 && zh != en, "\(zh) / \(en)")
        }
        info("当前语言：\(LanguageStore.shared.current.rawValue)")

        check("开机超过一天仍显示到分钟", Fmt.uptime(90_125) == L("uptime.daysHoursMinutes", 1, 1, 2))
        check("开机时长按完整分钟显示", Fmt.uptime(36_964) == L("uptime.hoursMinutes", 10, 16))

        // MARK: 3. 命中判定

        let topCenter = CGPoint(x: geometry.anchorX, y: geometry.screenTop - 8)
        let farAway = CGPoint(x: geometry.anchorX, y: geometry.screenTop - 500)
        check("悬浮刘海中心 → 展开", layout.shouldExpand(point: topCenter))
        check("屏幕中部 → 不展开", !layout.shouldExpand(point: farAway))
        let padding = CGPoint(x: layout.collapsedFrame.minX + 1, y: layout.collapsedFrame.midY)
        check("透明余量不触发展开", !layout.shouldExpand(point: padding))
        var dwell = HoverDwell()
        let sweep = (0...6).map { i in
            dwell.update(at: CGPoint(x: 4 * i, y: 0), now: Double(i) * 0.1)
        }
        check("缓慢横穿热区也不展开", !sweep.contains(true))
        check("轻微手抖不影响停留展开", dwell.update(at: CGPoint(x: 25, y: 2), now: 0.91))
        _ = dwell.update(at: nil, now: 1)
        check("离开或拖拽后重新计时", !dwell.update(at: CGPoint(x: 25, y: 2), now: 2))
        let bodyCenter = CGPoint(x: layout.expandedFrame.midX,
                                 y: layout.expandedFrame.minY + layout.bodyRect.height / 2)
        check("鼠标在面板体内 → 保持展开", layout.keepsExpanded(point: bodyCenter))
        check("鼠标移开 → 收起",
              !layout.keepsExpanded(point: CGPoint(x: layout.expandedFrame.minX - 120, y: bodyCenter.y)))

        // MARK: 4. 窗口与真实绘制

        let service = MonitorService()
        let controller = NotchPanelController(layout: layout, service: service)
        // 关掉真实鼠标轮询，保证测试可复现（不受当前物理鼠标位置影响）
        controller.hoverEnabled = false
        controller.start()
        pump(0.20)

        check("窗口已显示", controller.isWindowVisible)
        check("窗口层级 = statusBar(25)", controller.windowLevel == 25, "实际 \(controller.windowLevel)")
        check("收起态窗口 frame 正确", nearlyEqual(controller.windowFrame, layout.collapsedFrame),
              rect(controller.windowFrame))

        if let bitmap = controller.renderContentBitmap() {
            let maxAlpha = maxAlpha(bitmap)
            check("收起态完全不绘制内容（绝不会遮挡菜单栏）", maxAlpha < 24, "最大 alpha=\(maxAlpha)")
        }

        controller.forceState(.expanded, animated: false)
        pump(0.45)
        check("展开态窗口 frame 正确", nearlyEqual(controller.windowFrame, layout.expandedFrame),
              rect(controller.windowFrame))

        if let bitmap = controller.renderContentBitmap() {
            let scale = CGFloat(bitmap.pixelsWide) / max(layout.windowSize.width, 1)
            let cover = alphaCoverage(bitmap, region: layout.bodyRect, scale: scale)
            let center = alphaAt(bitmap, point: CGPoint(x: layout.bodyRect.midX, y: layout.bodyRect.midY), scale: scale)
            let outsideIsland = alphaAt(bitmap, point: CGPoint(x: 3, y: 3), scale: scale)
            let roundedCorner = alphaAt(bitmap, point: CGPoint(x: 2, y: layout.bodyRect.maxY - 2), scale: scale)
            info("绘制位图 \(bitmap.pixelsWide)×\(bitmap.pixelsHigh)px scale=\(scale) 面板体覆盖率 \(String(format: "%.1f%%", cover * 100))")
            check("面板体已渲染（覆盖率 > 90%）", cover > 0.90)
            check("面板体中心不透明", center > 200, "alpha=\(center)")
            check("岛颈以外的菜单栏区域保持透明", outsideIsland < 24, "alpha=\(outsideIsland)")
            // 圆角外允许有阴影（实测 alpha≈38），只要不是实心绘制即可
            check("面板体圆角外未被实心绘制", roundedCorner < 100, "alpha=\(roundedCorner)")
            dump(bitmap, suffix: "expanded")
        } else {
            check("面板离屏渲染可用", false, "bitmapImageRepForCachingDisplay 返回 nil")
        }

        controller.forceState(.collapsed, animated: false)
        pump(0.25)
        check("收起后窗口 frame 复位", nearlyEqual(controller.windowFrame, layout.collapsedFrame),
              rect(controller.windowFrame))

        // MARK: 4b. 常驻指示条（收起态画在刘海两侧的黑耳里）
        verifyIndicators(geometry: geometry, baseLayout: layout, service: service, prefs: prefs)

        // MARK: 4c. 形变动画（水滴展开）
        verifyIslandMorph(layout: layout, service: service)

        // MARK: 2d. 网络信息（IP / 网关）

        let network = service.snapshot?.network
        let ipv4Pattern = #"^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$"#
        if let ip = network?.ipAddress {
            check("能读到本机 IPv4 地址", ip.range(of: ipv4Pattern, options: .regularExpression) != nil,
                  "\(ip)（接口 \(network?.interfaceName ?? "—")）")
            check("IPv4 各段都在 0…255 内",
                  ip.split(separator: ".").allSatisfy { (Int($0) ?? 999) <= 255 }, ip)
        } else {
            info("没读到 IPv4（可能未联网），跳过地址格式检查")
        }
        if let gateway = network?.gateway {
            check("能读到默认网关", gateway.range(of: ipv4Pattern, options: .regularExpression) != nil,
                  gateway)
            check("网关与本机地址不重复", gateway != network?.ipAddress)
        } else {
            info("没读到默认网关，跳过")
        }
        if let kind = network?.connectionKind {
            check("能识别连接方式（Wi-Fi / 以太网 / 蜂窝…）",
                  ConnectionKind.allCases.contains(kind), kind.rawValue)
            info("连接方式：\(kind.rawValue)（接口 \(network?.interfaceName ?? "—")）")
        } else {
            info("没识别出连接方式，跳过")
        }
        // 托盘菜单里的"活动监视器"：能定位到系统自带 App
        if let monitorURL = SystemApp.activityMonitorURL() {
            check("能定位到系统自带的活动监视器",
                  monitorURL.lastPathComponent == "Activity Monitor.app"
                  && FileManager.default.fileExists(atPath: monitorURL.path),
                  monitorURL.path)
        } else {
            check("能定位到系统自带的活动监视器", false, "bundle id 与常见路径都没找到")
        }

        check("面板高度包含新增的网络信息行",
              Theme.bodyHeight == 273,
              "\(Theme.bodyHeight)（底行 12pt + 间距 6）")

        // MARK: 5. 采样数据（端到端）

        service.isPanelExpanded = true
        service.start()
        pump(1.4)

        if let snap = service.snapshot {
            info(String(format: "CPU 总 %.1f%% 每核心 %d 个 首核 %.1f%% 用户 %.1f%% 系统 %.1f%% 负载 %.2f",
                        snap.cpu.total * 100, snap.cpu.perCore.count,
                        (snap.cpu.perCore.first ?? 0) * 100,
                        snap.cpu.user * 100, snap.cpu.system * 100, snap.cpu.load1))
            info("内存 已用 \(Fmt.bytes(snap.memory.used)) / \(Fmt.bytes(snap.memory.total)) (\(Fmt.percent(snap.memory.usage, decimals: 0))) 交换 \(Fmt.bytes(snap.memory.swapUsed))")
            info("GPU \(snap.gpu.name ?? "?") 利用率 \(snap.gpu.utilization.map { Fmt.percent($0, decimals: 0) } ?? "不可用") 显存 \(snap.gpu.inUseMemory.map(Fmt.bytes) ?? "?")")
            info("网络 \(snap.network.interfaceName ?? "?") ↓\(Fmt.rate(snap.network.download)) ↑\(Fmt.rate(snap.network.upload))")
            info("磁盘 \(snap.disk.map { "\(Fmt.percent($0.usage, decimals: 0)) 已用，可用 \(Fmt.bytes($0.free))" } ?? "不可用")  采样耗时 \(String(format: "%.2f", service.lastSampleMillis)) ms")

            check("每核心数量 == 逻辑核心数", snap.cpu.perCore.count == service.coreCount,
                  "\(snap.cpu.perCore.count) vs \(service.coreCount)")
            check("内存总量 == 物理内存", snap.memory.total == ProcessInfo.processInfo.physicalMemory)
            check("内存已用 > 0", snap.memory.used > 0)
            check("CPU 占用率在 0...1", snap.cpu.total >= 0 && snap.cpu.total <= 1.0001, "\(snap.cpu.total)")
            check("每核心占用率均在 0...1", snap.cpu.perCore.allSatisfy { $0 >= 0 && $0 <= 1.0001 })
            check("CPU 至少有一个核心在动（非全 0）", snap.cpu.total > 0, "\(snap.cpu.total)")
            check("GPU 利用率可读", snap.gpu.utilization != nil,
                  snap.gpu.utilization.map { "\(Int($0 * 100))%" } ?? "nil")
            check("网络主接口可识别", snap.network.interfaceName != nil, snap.network.interfaceName ?? "nil")
            check("磁盘信息可读", snap.disk != nil)
            // 采样耗时：看多次采样的中位数（典型路径），不看某一拍。
            // 原因：温度是"每 N 拍刷一次、每次轮转读 8 个传感器"，那一拍本来就要 10–20ms，
            // 只有最后一拍的断言会偶发误报。
            // 直接用核心采样器同步计时 8 拍：
            // 不要读 service.lastSampleMillis —— sampleNow() 是异步的，
            // 连续读 8 次拿到的还是同一个旧值（碰巧是温度刷新拍就会误判成变慢）。
            let probeMonitor = SystemMonitor()
            _ = probeMonitor.sample()
            var durations: [Double] = []
            for _ in 0..<8 {
                let start = DispatchTime.now()
                _ = probeMonitor.sample()
                durations.append(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            }
            let sortedDurations = durations.sorted()
            let median = sortedDurations[sortedDurations.count / 2]
            let slowTicks = durations.filter { $0 > 10 }.count
            info(String(format: "采样耗时：中位 %.2f ms，最大 %.2f ms，>10ms 的拍数 %d/%d",
                        median, sortedDurations.last ?? 0, slowTicks, durations.count))
            check("典型采样耗时中位数 < 5 ms", median < 5, String(format: "%.2f ms", median))
            check("采样耗时上界 < 40 ms（温度刷新拍也在内）", (sortedDurations.last ?? 0) < 40,
                  String(format: "%.2f ms", sortedDurations.last ?? 0))
        } else {
            check("采样到数据", false, "snapshot 为 nil")
        }

        service.stop()
        controller.stop()

        // MARK: 6. 带真实数据的绘制（真实数值更长，用来确认没有截断）

        let dataService = MonitorService()
        let dataController = NotchPanelController(layout: layout, service: dataService)
        dataController.hoverEnabled = false
        dataController.start()
        dataController.forceState(.expanded, animated: false)
        dataService.isPanelExpanded = true
        dataService.start()
        pump(4.2) // 至少 3 拍，折线图才有形态
        if let bitmap = dataController.renderContentBitmap() {
            dump(bitmap, suffix: "data")
        }
        dataService.stop()
        dataController.stop()
        info("带数据渲染时的采样：\(dataService.sampleCount) 次，末次耗时 \(String(format: "%.2f", dataService.lastSampleMillis)) ms")

        // MARK: 7. 设置界面

        verifySettingsWindow(service: dataService)
        verifyWorkspace(layout: layout, service: dataService)

        // MARK: 8. 历史统计

        verifyHistory(service: dataService)
        verifyAI(service: dataService, geometry: geometry)

        print("=== 自检结果：\(checkCount - failures.count)/\(checkCount) 通过 ===")
        if !failures.isEmpty {
            print("失败项：\(failures.joined(separator: "、"))")
            exit(1)
        }
        print("SELFTEST RESULT: PASS")
        exit(0)
    }

    // MARK: - 工具

    /// 形变动画检查：progress=0 必须与物理刘海完全重合（这就是"完全收入灵动岛"），
    /// progress=1 必须等于岛颈 ∪ 面板体，中间帧必须是"半途"且不越出窗口。
    private static func verifyIslandMorph(layout: PanelLayout, service: MonitorService) {
        guard layout.notchRect.width > 1 else {
            info("缺口宽度异常，跳过形变动画检查")
            return
        }
        let notch = layout.notchRect
        let target = layout.tabRect.union(layout.bodyRect)

        func bounds(_ progress: CGFloat) -> CGRect {
            IslandShape(progress: progress, notch: notch, tab: layout.tabRect, body: layout.bodyRect,
                        bodyRadius: Theme.cornerRadius, tabRadius: Theme.tabCornerRadius)
                .path(in: .zero).boundingRect
        }

        // 无刘海屏：进度 0 必须正好是圆槽（这样和 AppKit 画的收起态无缝衔接）
        var slotLayout = layout
        slotLayout.geometry = ScreenGeometry(displayID: 99, name: "外接屏(合成)",
                                             screenFrame: layout.geometry.screenFrame,
                                             visibleFrame: layout.geometry.visibleFrame,
                                             menuBarHeight: layout.geometry.menuBarHeight,
                                             notchRect: ScreenGeometry.syntheticSlot(
                                                screenFrame: layout.geometry.screenFrame,
                                                menuBarHeight: layout.geometry.menuBarHeight),
                                             hasPhysicalNotch: false,
                                             backingScale: 1)
        let slotShape = { (p: CGFloat) in
            IslandShape(progress: p,
                        usesSlot: true,
                        slot: slotLayout.slotRectInExpandedWindow,
                        notch: slotLayout.notchRect,
                        tab: slotLayout.tabRect,
                        body: slotLayout.bodyRect,
                        bodyRadius: Theme.cornerRadius,
                        tabRadius: Theme.tabCornerRadius)
                .path(in: .zero).boundingRect
        }
        let slotStart = slotShape(0)
        let slotEnd = slotShape(1)
        info("合成屏形变：p=0 \(rect(slotStart))（圆槽 \(rect(slotLayout.slotRectInExpandedWindow))）p=1 \(rect(slotEnd))")
        check("合成屏：p=0 的轮廓正好是圆槽",
              nearlyEqual(slotStart, slotLayout.slotRectInExpandedWindow, tolerance: 1.5),
              "\(rect(slotStart))")
        // 关键：展开完成时轮廓必须**正好**是面板体本身 —— 圆槽不能还多出一截压在面板上
        check("合成屏：p=1 正好等于面板体（圆槽被完全吃掉）",
              nearlyEqual(slotEnd, slotLayout.bodyRect, tolerance: 1.5),
              "轮廓 \(rect(slotEnd)) vs 面板 \(rect(slotLayout.bodyRect))")
        // 中间帧必须是"一个形状"，不能出现上面一颗胶囊 + 下面一块面板的叠加：
        // 判据是中间帧高度落在圆槽与面板之间、且顶边单调下移
        let slotMid = slotShape(0.5)
        check("合成屏：中间帧是单一形状（高度介于圆槽与面板之间）",
              slotMid.height > slotStart.height + 2 && slotMid.height < slotEnd.height - 2,
              "高度 \(Int(slotMid.height))")

        let start = bounds(0)
        let end = bounds(1)
        let mid = bounds(0.5)
        info("形变轮廓：p=0 \(rect(start)) · p=0.5 \(rect(mid)) · p=1 \(rect(end))")

        check("p=0 轮廓与物理刘海完全重合（收起态彻底隐形）",
              start.width <= notch.width + 0.5 && start.height <= notch.height + 0.5
              && abs(start.midX - notch.midX) < 0.5,
              "\(rect(start)) vs 刘海 \(rect(notch))")
        check("p=1 轮廓 = 岛颈 ∪ 面板体",
              nearlyEqual(end, target, tolerance: 1.0), "\(rect(end)) vs \(rect(target))")
        check("中间帧确实是半途（既不是刘海也不是成品）",
              mid.height > notch.height * 0.2 && mid.height < layout.bodyRect.height,
              "高度 \(mid.height) vs 目标 \(layout.bodyRect.height)")
        check("形变过程全程不越出窗口",
              mid.maxX <= layout.windowSize.width + 0.5 && mid.maxY <= layout.windowSize.height + 0.5,
              rect(mid))

        // 导出几张中间帧，肉眼确认"水滴"形状
        let controller = NotchPanelController(layout: layout, service: service)
        controller.hoverEnabled = false
        controller.start()
        controller.forceState(.expanded, animated: false)
        pump(0.4)
        for progress in [CGFloat(0.25), 0.5, 0.75] {
            controller.setMorphProgressForTest(progress)
            pump(0.12)
            if let bitmap = controller.renderContentBitmap() {
                dump(bitmap, suffix: "morph-\(Int(progress * 100))")
            }
        }
        controller.stop()

        // ── 动画过程验证：展开必须"长出来"，不能瞬间出现 ──
        // 这是用户实际看到的那个 bug（收起有动效、展开是直接出现），所以要有断言守住：
        // 在展开动画进行中连续采样离屏渲染，必须采到"尺寸介于刘海和成品之间"的中间帧。
        let animated = NotchPanelController(layout: layout, service: service)
        animated.hoverEnabled = false
        animated.start()
        animated.forceState(.collapsed, animated: false)
        pump(0.3)

        let growing = NotchPanelController(layout: layout, service: service)
        growing.hoverEnabled = false
        growing.start()
        growing.forceState(.expanded, animated: true)
        var heights: [CGFloat] = []
        var timeline: [String] = []
        // 高度只需测中轴。Debug 下逐帧遍历整张 Retina 位图会错过后续动画帧。
        let centerStrip = CGRect(x: layout.bodyRect.midX - 1, y: 0, width: 2, height: layout.windowSize.height)
        let animationStart = Date()
        for _ in 0..<20 {
            pump(0.025)
            if let bitmap = growing.renderContentBitmap(),
               let bounds = alphaBounds(bitmap, region: centerStrip, scale: CGFloat(bitmap.pixelsWide) / max(layout.windowSize.width, 1)) {
                heights.append(bounds.height)
                timeline.append(String(format: "%.0fms:%d", Date().timeIntervalSince(animationStart) * 1000, Int(bounds.height)))
            }
        }
        info("展开时间线 \(timeline.joined(separator: " "))")
        pump(0.8)
        let settled = growing.renderContentBitmap().flatMap {
            alphaBounds($0, region: centerStrip, scale: CGFloat($0.pixelsWide) / max(layout.windowSize.width, 1))
        }
        info("展开动画采样到的高度序列：\(heights.map { Int($0) })（落定 \(settled.map { Int($0.height) } ?? -1)）")
        let intermediates = heights.filter { $0 > layout.notchRect.height + 4 && $0 < (settled?.height ?? 0) - 6 }
        check("展开动画确实有中间帧（不是瞬间出现）", intermediates.count >= 2,
              "中间帧 \(intermediates.count) 个：\(intermediates.map { Int($0) })")
        growing.stop()
        animated.stop()
    }

    /// 用真正的 AppKit 接收方读取历史图片，而不是只断言 writeObjects 返回 true。
    private static func verifyImageRecall(root: URL, defaults: UserDefaults, board: NSPasteboard) {
        guard let tiff = NSImage(systemSymbolName: "leaf.fill", accessibilityDescription: nil)?.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            check("准备剪贴板图片", false); return
        }
        let panel = NotchPanel(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        panel.allowsTyping = true
        check("点击历史条目不抢键盘焦点，搜索框仍可输入", panel.canBecomeKey && panel.becomesKeyOnlyIfNeeded
              && !ExportHandle.DragView(frame: .zero).needsPanelToBecomeKey && NSTextField().needsPanelToBecomeKey)
        for (type, bytes) in [(NSPasteboard.PasteboardType.tiff, tiff), (.png, png)] {
            let dir = root.appendingPathComponent(type.rawValue)
            let history = Workspace(directory: dir, defaults: defaults, pasteboard: board)
            history.setRecording(true)
            defer { history.setRecording(false) }
            board.clearContents(); board.setData(bytes, forType: type); history.captureChange()
            board.clearContents(); board.setString("new text", forType: .string); history.captureChange()
            guard let old = history.clips.last, old.kind == .image, history.clips.first?.kind == .text else {
                check("先图片再文本：" + type.rawValue, false); continue
            }
            history.copy(old)
            let item = board.pasteboardItems?.first
            let restoredPNG = item?.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }
            let restoredTIFF = item?.data(forType: .tiff).flatMap { NSBitmapImageRep(data: $0) }
            check("回选历史图片：" + type.rawValue + " 同一条目可读 PNG 和 TIFF、原图无损",
                  history.message == L("tools.copiedImage") && board.pasteboardItems?.count == 1 &&
                  item?.data(forType: type) == bytes && restoredPNG != nil && restoredTIFF != nil &&
                  board.string(forType: .string) == nil)
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
            editor.isRichText = true; editor.importsGraphics = true
            check("富文本框实际粘贴图片：" + type.rawValue, editor.readSelection(from: board) &&
                  editor.textStorage?.length == 1 && editor.textStorage?.attribute(.attachment, at: 0, effectiveRange: nil) != nil)
            history.captureChange()
            check("回写图片不重新采集：" + type.rawValue, history.clips.count == 2 && history.clips.first?.kind == .text)
            history.setRecording(false)
            let reopened = Workspace(directory: dir, defaults: defaults, pasteboard: board)
            board.clearContents(); board.setString("after relaunch", forType: .string)
            reopened.copy(old)
            check("重启和暂停记录后仍可复用图片：" + type.rawValue, board.data(forType: .png) != nil && NSImage(pasteboard: board) != nil)
            try? Data("broken".utf8).write(to: dir.appendingPathComponent(old.id.uuidString + ".clip"), options: .atomic)
            board.clearContents(); board.setString("keep this", forType: .string)
            reopened.copy(old)
            check("损坏图片不谎报成功且保留原剪贴板：" + type.rawValue,
                  reopened.message == L("tools.copyError") && board.string(forType: .string) == "keep this")
        }
    }

    /// Finder 的「复制图片文件」和「复制图像」走不同入口。用文件 URL 重放，再验证同一项的两种用途。
    private static func verifyFileImageRecall(root: URL, defaults: UserDefaults, board: NSPasteboard) {
        guard let data = NSImage(systemSymbolName: "leaf.fill", accessibilityDescription: nil)?.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: data) else { check("准备图片文件", false); return }
        let dir = root.appendingPathComponent("FinderHistory")
        let history = Workspace(directory: dir, defaults: defaults, pasteboard: board)
        history.setRecording(true)
        defer { history.setRecording(false) }
        var urls: [URL] = []
        for (ext, format) in [("png", NSBitmapImageRep.FileType.png), ("jpg", .jpeg)] {
            let url = root.appendingPathComponent("测试 图像 #1." + ext)
            guard let bytes = bitmap.representation(using: format, properties: [:]),
                  (try? bytes.write(to: url)) != nil else { check("生成图片文件：" + ext, false); continue }
            urls.append(url)
            board.clearContents(); board.writeObjects([url as NSURL]); history.captureChange()
            guard let old = history.clips.first, old.kind == .files else { check("采集文件地址", false); continue }
            board.clearContents(); board.setString("new text", forType: .string); history.captureChange()
            history.copy(old)
            let item = board.pasteboardItems?.first
            check("图片文件 → 文本 → 回选：同一项保留 URL、PNG、TIFF：" + ext,
                  board.pasteboardItems?.count == 1 && Workspace.fileURLs(board).map { $0.resolvingSymlinksInPath().path } == [url.resolvingSymlinksInPath().path] &&
                  item?.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) } != nil &&
                  item?.data(forType: .tiff).flatMap { NSBitmapImageRep(data: $0) } != nil)
            history.captureChange()
            check("图片文件回写不重复采集：" + ext, history.clips.first?.kind == .text && history.message == L("tools.copiedImage"))
            check("仅复制图片时不携带文件地址：" + ext, history.copy(old, imageOnly: true) &&
                  board.data(forType: .png) != nil && board.string(forType: .fileURL) == nil && Workspace.fileURLs(board).isEmpty)
            let reopened = Workspace(directory: dir, defaults: defaults, pasteboard: board)
            defer { reopened.stopTimer() }
            board.clearContents(); board.setString("after restart", forType: .string)
            if let record = reopened.clips.first(where: { $0.id == old.id }) { reopened.copy(record) }
            check("旧文件记录无需重新复制：" + ext, board.data(forType: .png) != nil && NSImage(pasteboard: board) != nil)
        }
        board.clearContents(); board.writeObjects(urls as [NSURL]); history.captureChange()
        if let group = history.clips.first { history.copy(group) }
        check("多张图片仍按整组文件粘贴", urls.count == 2 && Workspace.fileURLs(board).map { $0.resolvingSymlinksInPath().path } == urls.map { $0.resolvingSymlinksInPath().path })
    }

    /// 用独立目录的真实文件事件验证，绝不调用截屏命令或读取用户桌面。
    private static func verifyScreenshotShelf(root: URL, defaults: UserDefaults, board: NSPasteboard) {
        let folder = root.appendingPathComponent("Shots", isDirectory: true)
        let directory = root.appendingPathComponent("ShotStore")
        let workspace = Workspace(directory: directory, defaults: defaults, pasteboard: board)
        defer { workspace.watchScreenshots(in: nil); workspace.stopTimer() }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let data = NSImage(systemSymbolName: "leaf.fill", accessibilityDescription: nil)?.tiffRepresentation,
                  let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else {
                check("截图样本生成", false); return
            }
            let marker = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
            func mark(_ url: URL) throws {
                let result = marker.withUnsafeBytes {
                    setxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, $0.count, 0, 0)
                }
                if result != 0 { throw POSIXError(.EIO) }
            }
            func shot(_ name: String) throws -> URL {
                let url = folder.appendingPathComponent(name)
                try png.write(to: url, options: .atomic)
                try mark(url)
                return url
            }
            let old = try shot("old.png")
            board.clearContents(); board.setString("untouched", forType: .string)
            workspace.watchScreenshots(in: folder)
            pump(0.1)
            try mark(old)
            try png.write(to: folder.appendingPathComponent("Screenshot 2026.png"))
            let temp = try shot(".pending.png")
            let final = folder.appendingPathComponent("区域截图.png")
            try fm.moveItem(at: temp, to: final)
            let second = try shot("Full Screen.png")
            let end = Date().addingTimeInterval(3)
            while workspace.files.count < 2 && Date() < end { pump(0.05) }
            check("系统截图自动暂存：仅新截图，兼容隐藏文件改名与连续截图",
                  Set(workspace.files.map(\.name)) == [final.lastPathComponent, second.lastPathComponent] && workspace.files.count == 2)
            check("自动暂存不改变剪贴板或原文件", board.string(forType: .string) == "untouched" && (try? Data(contentsOf: final)) == png)
            let reopened = Workspace(directory: directory, defaults: defaults, pasteboard: board)
            check("自动暂存的截图重启保留引用", reopened.files.count == 2 && reopened.files.allSatisfy { $0.resolve() != nil })
            workspace.remove(Set(workspace.files.map(\.id)))
            try mark(final)
            pump(0.65)
            check("清空后同一截图不因属性更新再次暂存", workspace.files.isEmpty && fm.fileExists(atPath: final.path))
            workspace.screenshotsEnabled = false
            _ = try shot("off.png")
            pump(0.5)
            check("截图开关关闭并持久化", workspace.files.isEmpty && defaults.object(forKey: "tools.screenshotsEnabled") as? Bool == false)
            workspace.shelfEnabled = false
            workspace.screenshotsEnabled = true
            _ = try shot("no-shelf.png")
            pump(0.5)
            check("暂存区停用时不监听截图", workspace.files.isEmpty)
        } catch { check("模拟截图事件", false, String(describing: error)) }
    }

    private static func verifyBatchExport(root: URL, board: NSPasteboard, defaults: UserDefaults) {
        let fm = FileManager.default
        let path = root.appendingPathComponent("Downloads")
        let storage = root.appendingPathComponent("BatchStore")
        let shelf = Workspace(directory: storage, defaults: defaults, pasteboard: board)
        defer { shelf.remove(Set(shelf.files.map(\.id))); board.clearContents() }
        do {
            try fm.createDirectory(at: path.appendingPathComponent("other"), withIntermediateDirectories: true)
            let files = ["文稿 1.txt", "@Video #2.mov", "other/文稿 1.txt"].map { path.appendingPathComponent($0) }
            for (i, file) in files.enumerated() { try Data([UInt8(i)]).write(to: file) }
            let refs = try files.map(ShelfFile.init)
            let selection = ShelfSelection.all
            let plain = try DragExport(files: selection.resolve(in: refs))
            defer { plain.finish(accepted: false) }
            board.clearContents()
            let written = board.writeObjects(plain.urls as [NSURL])
            let incoming = Workspace.fileURLs(board)
            check("三文件拖出清单逐项可读，中文、空格、#、同名不覆盖", written && plain.matches(incoming)
                  && incoming.count == 3 && Set(incoming.map(\.lastPathComponent)).count == 3
                  && incoming.enumerated().allSatisfy { (try? Data(contentsOf: $0.element)) == Data([UInt8($0.offset)]) })
            check("拖放板缺一项不能按完整批次清除", !plain.matches(Array(incoming.dropFirst())))
            check("实时全部拖出包含第三项", shelf.stage(Array(files.prefix(2))) && shelf.stage([files[2]])
                  && selection.resolve(in: shelf.files).count == 3)
            let chosen = Set(shelf.files.suffix(2).map(\.id))
            check("所选和单行独立于全部拖出", ShelfSelection.selected(chosen).resolve(in: shelf.files).count == 2
                  && ShelfSelection.row(refs[0].id).resolve(in: refs).count == 1)
            let sub = path.appendingPathComponent("folder")
            try fm.createDirectory(at: sub, withIntermediateDirectories: false)
            try Data([9]).write(to: sub.appendingPathComponent("nested.txt"))
            let archive = try DragExport(files: shelf.files + [ShelfFile(sub)], archive: true)
            defer { archive.finish(accepted: false) }
            board.clearContents(); board.writeObjects(archive.urls as [NSURL])
            let output = Workspace.fileURLs(board)
            guard output.count == 1, let url = output.first, url.pathExtension == "zip" else {
                check("只拖出一份 ZIP", false); return
            }
            let unpacked = root.appendingPathComponent("Unpacked")
            try fm.createDirectory(at: unpacked, withIntermediateDirectories: false)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            task.arguments = ["-x", "-k", url.path, unpacked.path]
            try task.run(); task.waitUntilExit()
            let names = ["文稿 1.txt", "@Video #2.mov", "文稿 1 (2).txt", "folder/nested.txt"]
            check("ZIP 可独立解压，三个文件和子目录内容完整", task.terminationStatus == 0 && zip(names, [0, 1, 2, 9]).allSatisfy {
                (try? Data(contentsOf: unpacked.appendingPathComponent($0.0))) == Data([UInt8($0.1)])
            })
            archive.finish(accepted: false)
            check("取消打包拖出只清理 ZIP，保留列表和原文件", !fm.fileExists(atPath: url.path) && shelf.files.count == 3 && files.allSatisfy { fm.fileExists(atPath: $0.path) })
            let broken = NSPasteboardItem(); broken.setString("invalid", forType: .fileURL)
            board.clearContents(); board.writeObjects([files[0] as NSURL, broken, files[2] as NSURL])
            check("部分文件 URL 失效时不接受残缺的列表", Workspace.fileURLs(board).isEmpty)
            try fm.removeItem(at: files[1])
            check("缺一文件时整批拒绝导出和打包", (try? DragExport(files: refs)) == nil && (try? DragExport(files: refs, archive: true)) == nil)
        } catch { check("批量拖出与 ZIP 验证", false, String(describing: error)) }
        var approach = FileApproach()
        approach.finish(count: 2)
        check("旧拖放板不会激活，类型晚到可重试", !approach.recognize(count: 2, hasFiles: true)
              && !approach.recognize(count: 3, hasFiles: false) && approach.recognize(count: 3, hasFiles: true))
        check("重复靠近仍能识别同一次拖放", approach.recognize(count: 3, hasFiles: false))
        approach.finish(count: 3)
        check("下一次文件拖放可重新触发", !approach.recognize(count: 3, hasFiles: true) && approach.recognize(count: 4, hasFiles: true))
    }

    /// 所有剪贴板断言只使用进程专用的粘贴板与临时目录，不触碰系统复制内容。
    private static func verifyWorkspace(layout: PanelLayout, service: MonitorService) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LiteStats-\(UUID().uuidString)")
        let suite = "test.tools.\(UUID().uuidString)"
        let board = NSPasteboard.withUniqueName()
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let workspace = Workspace(directory: root.appendingPathComponent("Local"), defaults: defaults, pasteboard: board)
        defer { workspace.stopTimer() }
        verifyBatchExport(root: root, board: board, defaults: defaults)
        let examples = root.appendingPathComponent("Travel")
        let note = examples.appendingPathComponent("Travel Notes.txt")
        let folder = examples.appendingPathComponent("Photos")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "Sample file".write(to: note, atomically: true, encoding: .utf8)
        } catch { check("文件测试数据准备", false); return }
        board.clearContents()
        _ = board.writeObjects([note as NSURL, folder as NSURL])
        let urls = Workspace.fileURLs(board)
        check("从拖放板取得文件和目录", urls.count == 2 && workspace.stage(urls))
        if let id = workspace.files.first?.id {
            workspace.completeExport(ids: [id], operation: [])
            check("拖出取消保留文件", workspace.files.count == 2)
            workspace.completeExport(ids: [id], operation: .copy)
            check("拖出成功仅移除暂存引用", workspace.files.count == 1 && FileManager.default.fileExists(atPath: note.path))
            _ = workspace.stage([note])
        }
        do {
            let doc = try ShelfFile(note)
            let export = try DragExport(files: [doc])
            defer { export.finish(accepted: false) }
            guard let staged = export.urls.first else { check("拖出准备", false); return }
            check("临时目录拖出提供可读独立快照，保留名称和原件",
                  staged.lastPathComponent == note.lastPathComponent && staged.standardizedFileURL != note.standardizedFileURL &&
                  (try? Data(contentsOf: staged)) == (try? Data(contentsOf: note)))
            board.clearContents(); board.writeObjects(export.urls as [NSURL])
            check("接收端识别拖出文件 URL", Workspace.fileURLs(board).first?.lastPathComponent == note.lastPathComponent)
            let captured = workspace.files.first { $0.name == note.lastPathComponent }
            check("拖入时即暂存副本，拖出直接使用同一文件", captured?.hasSnapshot == true && captured.map {
                (try? DragExport(files: [$0]).urls.first) == $0.resolve()?.standardizedFileURL
            } == true)
            check("聊天容器需要快照，普通桌面文件无需克隆",
                  ShelfCache.isTransient(URL.homeDirectory.appendingPathComponent("Library/Containers/example/clip.mov")) &&
                  !ShelfCache.isTransient(URL.desktopDirectory.appendingPathComponent("clip.mov")))
        } catch { check("隔离拖出验证", false, String(describing: error)) }
        let top = layout.geometry.screenTop - layout.bandHeight
        let x = layout.geometry.anchorX
        check("文件接近时先提示、再展开、远离时撤销",
              FileApproach.phase(at: CGPoint(x: x, y: top - 102), layout: layout) == .hint &&
              FileApproach.phase(at: CGPoint(x: x, y: top - 30), layout: layout) == .receive &&
              FileApproach.phase(at: CGPoint(x: x, y: top - 330), layout: layout) == .far)
        check("剪贴板默认不记录，仅首次提供开启入口", !workspace.recording && !workspace.clipboardConfigured && workspace.clips.isEmpty)
        workspace.setRecording(true)
        check("开启后悬浮窗不再提供记录开关", workspace.clipboardConfigured && workspace.recording)
        workspace.captureChange()
        check("开启不补录旧内容", workspace.clips.isEmpty)
        board.clearContents()
        board.setString("private sample", forType: .string)
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        workspace.captureChange()
        check("跳过明确标记的敏感文本", workspace.clips.isEmpty)
        for value in ["Design notes", "https://example.org/", "let message = \"Hello\"\n"] {
            board.clearContents(); board.setString(value, forType: .string); workspace.captureChange()
        }
        if let item = workspace.clips.first {
            workspace.favorite(item.id)
            workspace.copy(item)
            workspace.captureChange()
            check("代码格式与换行无损，复制自身不重复记录", board.string(forType: .string) == "let message = \"Hello\"\n" && workspace.clips.count == 3)
        }
        board.clearContents(); _ = board.writeObjects([note as NSURL, folder as NSURL]); workspace.captureChange()
        board.clearContents()
        if let icon = NSImage(systemSymbolName: "leaf.fill", accessibilityDescription: nil)?.tiffRepresentation {
            board.setData(icon, forType: .tiff); workspace.captureChange()
        }
        check("五类内容均可记录", workspace.clips.map(\.kind) == [.image, .files, .code, .link, .text])
        if let item = workspace.clips.first {
            workspace.copy(item)
            check("图片缩略图与原始数据回写", workspace.previewURL(item).flatMap { NSImage(contentsOf: $0) } != nil && board.data(forType: .tiff) != nil)
        }
        workspace.setRecording(false)
        board.clearContents(); board.setString("ignored", forType: .string); workspace.captureChange()
        check("暂停停止采集", workspace.clips.count == 5)
        let restored = Workspace(directory: root.appendingPathComponent("Local"), defaults: defaults, pasteboard: board)
        check("设置暂停后重启不会再次引导或自动恢复", restored.clipboardConfigured && !restored.recording)
        check("重启保留引用和收藏", restored.files.count == 2 && restored.clips.filter(\.favorite).count == 1)
        let controller = NotchPanelController(layout: layout, service: service, workspace: restored)
        controller.hoverEnabled = false
        controller.start()
        controller.forceState(.expanded, animated: false)
        check("重新展开时有文件默认进入暂存", controller.presentation.page == .shelf)
        controller.forceState(.collapsed, animated: false)
        controller.show(.clipboard)
        check("明确打开剪贴板时不被暂存抢占", controller.presentation.page == .clipboard)
        controller.forceState(.collapsed, animated: false)
        controller.presentation.isPinned = false
        restored.shelfEnabled = false
        controller.forceState(.expanded, animated: false)
        check("暂存关闭时默认进入监控", controller.presentation.page == .monitor)
        restored.shelfEnabled = true
        let preview = examples.appendingPathComponent("Sunset.png")
        let demo = NSImage(size: NSSize(width: 160, height: 96), flipped: false) { rect in
            NSGradient(starting: .systemIndigo, ending: .systemOrange)?.draw(in: rect, angle: -90)
            NSColor.systemYellow.setFill()
            NSBezierPath(ovalIn: NSRect(x: 87, y: 30, width: 37, height: 37)).fill()
            NSColor(calibratedRed: 0.17, green: 0.13, blue: 0.34, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: -80, y: -80, width: 340, height: 116)).fill()
            return true
        }
        if let data = demo.tiffRepresentation, let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
            try? png.write(to: preview)
            check("图片文件可在暂存与剪贴板中用于预览", restored.stage([preview]))
            restored.setRecording(true)
            board.clearContents(); board.writeObjects([preview as NSURL]); restored.captureChange()
            restored.setRecording(false)
            if let first = restored.clips.first { check("文件预览解析不丢失书签", restored.previewURL(first)?.lastPathComponent == preview.lastPathComponent) }
        }
        for (page, name) in [(PanelPresentation.Page.monitor, "tools-monitor"), (.shelf, "shelf"), (.clipboard, "clipboard")] {
            controller.presentation.page = page
            pump(0.25)
            if let bitmap = controller.renderContentBitmap() {
                check("工具面板绘制：" + name, maxAlpha(bitmap) == 255)
                dump(bitmap, suffix: name)
            } else { check("工具面板绘制：" + name, false) }
        }
        let prefs = Preferences(defaults: defaults)
        let normal = AppDelegate.standardLayout(geometry: layout.geometry, preferences: prefs)
        for scale in [0.75, 1.25, 1.50] {
            prefs.panelScale = scale
            let adjusted = AppDelegate.standardLayout(geometry: layout.geometry, preferences: prefs)
            controller.applyLayout(adjusted)
            controller.presentation.page = .shelf
            pump(0.15)
            check("缩放 \(Int(scale * 100))% 保持刘海、中心和命中区域一致",
                  adjusted.collapsedFrame == normal.collapsedFrame && adjusted.expandedFrame.contains(adjusted.collapsedFrame)
                  && abs(adjusted.bodyRect.midX + adjusted.expandedFrame.minX - layout.geometry.anchorX) < 0.5
                  && abs(controller.windowFrame.width - adjusted.expandedFrame.width) <= 1
                  && adjusted.keepsExpanded(point: CGPoint(x: layout.geometry.anchorX, y: controller.windowFrame.minY + 2)))
            if let bitmap = controller.renderContentBitmap() {
                dump(bitmap, suffix: "scale-\(Int(scale * 100))")
            }
        }
        let reread = Preferences(defaults: defaults)
        check("悬浮窗缩放持久化", reread.panelScale == 1.5)
        var changes = 0
        reread.onGeometryChange = { changes += 1 }
        reread.panelScale = 0.1
        reread.panelScale = 0.75
        reread.panelScale = .nan
        check("缩放值限幅且每次有效修改只更新一次", changes == 2 && reread.panelScale == 1)
        reread.earHeightAdjustment = -1
        reread.earHeightAdjustment = -1
        check("黑耳高度持久化且不重复触发布局", changes == 3 && Preferences(defaults: defaults).earHeightAdjustment == -1)
        reread.earHeightAdjustment = Int.min
        check("黑耳微调限幅", reread.earHeightAdjustment == -4)
        let compact = CGRect(x: -480, y: -280, width: 480, height: 360)
        let external = ScreenGeometry(displayID: 101, name: "small", screenFrame: compact, visibleFrame: compact,
                                      menuBarHeight: 30, notchRect: ScreenGeometry.syntheticSlot(screenFrame: compact, menuBarHeight: 30),
                                      hasPhysicalNotch: false, backingScale: 1)
        for factor: CGFloat in [1, 2] {
            let physical = ScreenGeometry(displayID: 102, name: "notch", screenFrame: compact, visibleFrame: compact,
                                          menuBarHeight: 39, notchRect: CGRect(x: -330, y: compact.maxY - 38, width: 180, height: 38),
                                          hasPhysicalNotch: true, backingScale: factor)
            var ears = PanelLayout(geometry: physical)
            ears.leftEarActive = true; ears.rightEarActive = true
            let automatic = ears.indicatorHeight
            ears.earHeightAdjustment = -1
            check("黑耳 \(Int(factor))× 单步恰好 1 px", (automatic - ears.indicatorHeight) * factor == 1 && ears.indicatorHeight == 38)
            ears.earHeightAdjustment = -4
            let y = physical.notchRect.minY + 0.5 / factor
            check("缩短左右耳只收窄两侧命中区域 \(Int(factor))×",
                  ears.shouldExpand(point: CGPoint(x: physical.anchorX, y: y))
                  && !ears.shouldExpand(point: CGPoint(x: physical.notchRect.minX - 2, y: y))
                  && !ears.shouldExpand(point: CGPoint(x: physical.notchRect.maxX + 2, y: y)))
            ears.earHeightAdjustment = 4
            check("黑耳增高不越过菜单栏 \(Int(factor))×", ears.indicatorHeight == 39 && ears.earPixelRange.upperBound == Int(39 * factor))
        }
        let fitted = AppDelegate.standardLayout(geometry: external, preferences: prefs)
        var slot = fitted; slot.earHeightAdjustment = -4
        check("黑耳高度不改变无刘海圆槽", slot.slotRect == fitted.slotRect && slot.indicatorHeight == fitted.indicatorHeight)
        check("小屏按可用区域限制缩放", compact.contains(fitted.expandedFrame) && fitted.contentScale < 1.5)
        prefs.panelScale = 0.75
        prefs.earWidth = 160; prefs.leftIndicator = .cpu; prefs.rightIndicator = .memory
        let mini = AppDelegate.standardLayout(geometry: external, preferences: prefs)
        let shape = IslandShape(progress: 1, usesSlot: true, slot: mini.slotRectInExpandedWindow,
                                notch: mini.notchRect, tab: mini.tabRect, body: mini.bodyRect,
                                bodyRadius: mini.cornerRadius, tabRadius: Theme.tabCornerRadius)
        check("最小面板小于最大圆槽时仍有完整轮廓", mini.panelWidth < mini.slotRect.width && nearlyEqual(shape.path(in: .zero).boundingRect, mini.bodyRect))
        controller.applyLayout(layout)
        let menu = StatusItemController(onOpenSettings: {}, onOpenHistory: {})
        menu.rebuildMenu()
        check("菜单仅保留历史、活动监视器、设置与退出", menu.menuTitles.filter { !$0.isEmpty }.count == 4 && !menu.menuTitles.contains(L("tools.fans")) && !menu.menuTitles.contains(L("tools.clipboard")) && !menu.menuTitles.contains(L("tools.shelf")))
        menu.remove()
        restored.remove(Set(restored.files.map(\.id)))
        controller.forceState(.collapsed, animated: false)
        controller.forceState(.expanded, animated: false)
        check("清空后默认回监控，不改动原文件", controller.presentation.page == .monitor && FileManager.default.fileExists(atPath: note.path))
        controller.presentation.page = .shelf
        pump(0.15)
        if let bitmap = controller.renderContentBitmap() { dump(bitmap, suffix: "shelf-empty") }
        var draft = FanPlan(); draft.fixedRPM = 3694
        defaults.set(try? JSONEncoder().encode(draft), forKey: "tools.fanDraft")
        if Bundle.main.bundleURL.pathExtension == "app" {
            check("应用与辅助服务均可读取签名摘要", FanAuthorization.codeHash()?.count == 40 && FanAuthorization.codeHash(FanAuthorization.helper)?.count == 40)
            check("风扇辅助程序摘要与主程序绑定", FanAuthorization.digest.map { FanAuthorization.matches(FanAuthorization.helper, digest: $0) } == true)
        }
        controller.show(.fans)
        pump(0.4)
        check("悬浮窗风扇页加载并迁移旧转速", controller.presentation.page == .fans && restored.fanSession.draft.fixedRPM == 3700 &&
              restored.fanSession.draft.mode == .boost && restored.fanSession.active == nil)
        for (mode, name) in [(FanPlan.Mode.boost, "fan-plan"), (.fixed, "fan-fixed")] {
            restored.fanSession.draft.mode = mode
            pump(0.2)
            if let bitmap = controller.renderContentBitmap() {
                dump(bitmap, suffix: name)
                check("悬浮窗风扇页绘制：" + name, maxAlpha(bitmap) == 255)
            } else { check("悬浮窗风扇页绘制：" + name, false) }
        }
        controller.stop()
        verifyImageRecall(root: root, defaults: defaults, board: board)
        verifyFileImageRecall(root: root, defaults: defaults, board: board)
        verifyScreenshotShelf(root: root, defaults: defaults, board: board)
    }

    /// 历史统计：临时目录里的端到端（灌数据 → 汇总非空 → 清空归零 → 窗口能渲染）
    private static func verifyHistory(service: MonitorService) {
        let adaptive = MonitorService()
        adaptive.setIntervals(expanded: 0.5, collapsed: 10)
        adaptive.setEventCapture(true)
        check("疑似高负载时复用原计时器提速", adaptive.interval == 1)
        adaptive.setEventCapture(false)
        check("恢复后还原用户采样间隔", adaptive.interval == 10)
        adaptive.setIntervals(expanded: 1, collapsed: 0.5)
        adaptive.setEventCapture(true)
        check("已有高频采样不降速", adaptive.interval == 0.5)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("litestats-selftest-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        guard let store = try? HistoryStore(directory: directory) else {
            check("历史存储可在指定目录创建", false, directory.path)
            return
        }
        check("历史存储可在指定目录创建", true, directory.path)
        check("初始时无历史数据", store.storageBytes == 0, "\(store.storageBytes) 字节")

        // 灌入真实快照（每拍记为 1 秒；store 内部按分钟聚合）
        let monitor = SystemMonitor()
        _ = monitor.sample()
        for _ in 0..<40 {
            let snapshot = monitor.sample()
            store.record(snapshot: snapshot, interval: 1)
        }
        // 也灌一点按应用的数据，顺便验证聚合路径
        store.record(appSamples: [
            AppUsageSample(name: "Safari", path: "/Applications/Safari.app", cpuSeconds: 1.2,
                           memoryBytes: 400 * 1_048_576, networkIn: 5_000_000, networkOut: 200_000),
            AppUsageSample(name: "Xcode", path: "/Applications/Xcode.app", cpuSeconds: 8.5,
                           memoryBytes: 2_000 * 1_048_576, networkIn: 100_000, networkOut: 50_000),
        ], interval: 5)
        store.flush()

        let summary = store.today()
        info(String(format: "历史汇总：网络 ↓%@ ↑%@ CPU %.2f 核·秒 应用 %d 个 存储 %.1f KB",
                    Fmt.bytes(summary.networkIn), Fmt.bytes(summary.networkOut),
                    summary.cpuSeconds, summary.apps.count, Double(store.storageBytes) / 1024))
        check("历史汇总记录了 CPU 时间", summary.cpuSeconds > 0, "\(summary.cpuSeconds)")
        check("历史汇总有应用维度数据", !summary.apps.isEmpty, "\(summary.apps.count) 个")
        check("应用排行按影响降序（Xcode 应排在 Safari 前）",
              summary.apps.first?.name == "Xcode", summary.apps.map(\.name).joined(separator: ","))

        // 日历网格纯计算：月首对齐、天数、周一起始
        var components = DateComponents()
        components.year = 2026
        components.month = 10
        components.day = 1
        if let october = Calendar.current.date(from: components) {
            let weeks = HistoryCalendar.weeks(in: october)
            let days = weeks.flatMap { $0 }.compactMap { $0 }
            check("日历：2026 年 10 月有 31 天", days.count == 31, "\(days.count)")
            check("日历：固定 6 周 × 7 天网格",
                  weeks.count == 6 && weeks.allSatisfy { $0.count == 7 },
                  "\(weeks.count) 周")
            if let first = days.first, let last = days.last {
                check("日历：首格 = 10 月 1 日", Calendar.current.component(.day, from: first) == 1)
                check("日历：末格 = 10 月 31 日", Calendar.current.component(.day, from: last) == 31)
                // 周一起始：1 号是周四 → 第一行应有 3 个空位（周一~周三）
                let leadingNils = weeks[0].prefix { $0 == nil }.count
                check("日历：周一起始对齐（10/1 是周四 → 前置 3 个空位）", leadingNils == 3, "\(leadingNils)")
            }
            check("日历：今天能被识别",
                  HistoryCalendar.isCurrentMonth(HistoryCalendar.startOfMonth(for: Date())))
        } else {
            check("日历：能构造测试月份", false)
        }

        // 多日视图：悬浮标题与"当天总量"
        let calendar = Calendar.current
        func day(_ month: Int, _ dayOfMonth: Int, hour: Int) -> Date? {
            calendar.date(from: DateComponents(year: 2026, month: month, day: dayOfMonth, hour: hour))
        }
        if let d10 = day(10, 10, hour: 9), let d10b = day(10, 10, hour: 15),
           let d11 = day(10, 11, hour: 9) {
            func bucket(_ date: Date, cpu: Double, net: UInt64, memory: Double = 0, seconds: Double = 60) -> HourlyBucket {
                HourlyBucket(hourStart: date, cpuSeconds: cpu, gpuPercentAverage: 0,
                             memoryBytesAverage: memory, networkIn: net, networkOut: 0,
                             sampleCount: 30, coveredSeconds: seconds)
            }
            let hourly = [bucket(d10, cpu: 100, net: 1_000_000, memory: 8, seconds: 30),
                          bucket(d10b, cpu: 300, net: 2_000_000, memory: 16, seconds: 90),
                          bucket(d11, cpu: 50, net: 500_000)]

            // 标题：单日按钟点、多日按月日（用户反馈过"10 号显示成 10:00"）
            let multiDayTitle = HistoryChartData.tooltipTitle(label: "10", date: d10,
                                                              isSingleDay: false, language: .chinese)
            check("多日悬浮标题按月日（不是 10:00）",
                  multiDayTitle.contains("10") && !multiDayTitle.contains(":"), multiDayTitle)
            check("单日悬浮标题按钟点",
                  HistoryChartData.tooltipTitle(label: "17", date: d10, isSingleDay: true) == "17:00",
                  HistoryChartData.tooltipTitle(label: "17", date: d10, isSingleDay: true))

            // 汇总：10 号 = 9 点 + 15 点 两个桶相加，11 号 单独一天
            let cpuDays = HistoryChartData.dailyTotals(hourly: hourly, metric: .cpu)
            let netDays = HistoryChartData.dailyTotals(hourly: hourly, metric: .network)
            let memoryDays = HistoryChartData.dailyTotals(hourly: hourly, metric: .memory)
            check("日历与趋势图内存按记录时长加权，不按拍数或小时相加", memoryDays.first?.total == 14)
            check("多日视图按天分组（3 个小时桶 → 2 天）", cpuDays.count == 2)
            check("CPU 按记录时长和核心数归一化", abs(HistoryMetric.cpu.aggregate(Array(hourly.prefix(2)), cores: 8) - 400 / 960) < 0.0001)
            check("次日 CPU 不丢失", cpuDays.last?.total == 50 / 60 / Double(HistoryMetric.cores))
            let match = HistoryReport.compare([hourly[2]], with: Array(hourly.prefix(2)), selection: .today,
                                              now: d11.addingTimeInterval(3600))
            check("比较只配对前一天相同的小时", match.previous == [hourly[0]] && match.current == [hourly[2]])
            check("未结束的小时不与完整小时对比", HistoryReport.compare([hourly[2]], with: [hourly[0]], selection: .today, now: d11.addingTimeInterval(1200)).current.isEmpty)
            check("多日视图的流量同样按天汇总（10 号 = 3MB）",
                  netDays.first.map { $0.total == 3_000_000 } ?? false,
                  String(describing: netDays.first?.total))
        } else {
            check("能构造多日测试数据", false)
        }

        // 核心柱状图：面板宽度固定，只有柱宽随核心数变化
        let panelWidth = Theme.panelWidth - Theme.padding * 2
        var widths: [Int: CGFloat] = [:]
        for coreCount in [6, 8, 10, 12, 15, 18, 24, 32] {
            let spacing = CoreGridLayout.spacing(coreCount: coreCount)
            let width = CoreGridLayout.columnWidth(coreCount: coreCount, width: panelWidth,
                                                   spacing: spacing)
            widths[coreCount] = width
            // 所有柱子 + 间距必须正好填满内容宽度，不能溢出
            let used = width * CGFloat(coreCount) + spacing * CGFloat(coreCount - 1)
            check("核心 \(coreCount) 核：柱子总宽不超出面板",
                  used <= panelWidth + 0.01 && width >= 1,
                  String(format: "柱宽 %.1fpt，占用 %.1f/%.1fpt", width, used, panelWidth))
        }
        info("柱宽随核心数变化：" + [6, 8, 10, 15, 24, 32].map {
            "\($0)核=\(String(format: "%.1f", widths[$0] ?? 0))pt"
        }.joined(separator: " "))
        check("核数越多柱越细（不换行、不改窗口宽度）",
              (widths[6] ?? 0) > (widths[15] ?? 0) && (widths[15] ?? 0) > (widths[32] ?? 0),
              "6核 \(Int(widths[6] ?? 0))pt > 15核 \(Int(widths[15] ?? 0))pt > 32核 \(Int(widths[32] ?? 0))pt")
        check("15 核（本机）保留百分比数字", CoreGridLayout.showsLabels(columnWidth: widths[15] ?? 0))
        check("24 / 32 核自动隐藏数字（列宽不够，避免糊成一团）",
              !CoreGridLayout.showsLabels(columnWidth: widths[24] ?? 0)
              && !CoreGridLayout.showsLabels(columnWidth: widths[32] ?? 0),
              String(format: "24核 %.1fpt / 32核 %.1fpt", widths[24] ?? 0, widths[32] ?? 0))

        if let day = day(10, 10, hour: 17) {
            let range = HistorySelection.day(day).range(now: Date())
            let empty = HistoryReport.slots(hours: [], range: range, singleDay: true)
            check("普通日期保留 24 个空时段", empty.count == 24 && empty.allSatisfy(\.isEmpty))
            let slots = HistoryReport.slots(hours: [HourlyBucket(hourStart: day, cpuSeconds: 0, gpuPercentAverage: 0, memoryBytesAverage: 0, networkIn: 0, networkOut: 0, sampleCount: 1, coveredSeconds: 2)], range: range, singleDay: true)
            check("17 点有采样但负载为 0，不等同于无记录", slots.count == 24 && !slots[17].isEmpty && slots.filter(\.isEmpty).count == 23)
            check("选中 17 点只查询 17:00–18:00", slots[17].id == day && slots[17].interval.end == day.addingTimeInterval(3600))
        }

        // 独立临时目录：模拟两周有空档的负载，覆盖同期比较与逐小时应用归属。
        let base = monitor.sample()
        let today = calendar.startOfDay(for: Date())
        let now = Date()
        for dayOffset in 0...13 {
            guard let dayStart = calendar.date(byAdding: .day, value: -dayOffset, to: today) else { continue }
            for hour in [7, 8, 9, 10, 11, 12, 14, 15, 16, 17, 19, 20, 21] {
                guard let stamp = calendar.date(byAdding: .hour, value: hour, to: dayStart),
                      stamp.addingTimeInterval(3600) <= now else { continue }
                let factor = Double((hour * 5 + dayOffset * 7) % 13 + 1)
                let load = (hour == 10 ? 0.51 : 0.05) + factor * 0.022
                let cpu = CPUStats(total: load, user: load, system: 0, idle: 1 - load, perCore: [],
                                   coreCount: HistoryMetric.cores, load1: 0, load5: 0, load15: 0)
                let snapshot = SystemSnapshot(
                    timestamp: stamp, cpu: cpu, memory: base.memory, gpu: base.gpu,
                    network: NetworkStats(download: factor * 12_000, upload: factor * 2_000,
                                          received: 0, sent: 0, interfaceName: nil, isConnected: true),
                    disk: base.disk, uptime: base.uptime, awakeTime: base.awakeTime, thermalState: base.thermalState,
                    sampleIndex: 1, thermal: base.thermal)
                store.record(snapshot: snapshot, interval: 3600)
                let names = ["Xcode", "Safari", "WindowServer", "Finder", "Mail", "Music"]
                let samples = names.enumerated().map { i, name in
                    AppUsageSample(name: name, path: nil, cpuSeconds: load * 7200 / Double(i + 1),
                                   memoryBytes: UInt64(2_200_000_000 / (i + 1)),
                                   networkIn: UInt64(factor * (i == 1 ? 28_000_000 : 1_200_000)),
                                   networkOut: UInt64(200_000 * (i + 1)))
                }
                store.record(appSamples: samples, at: stamp)
            }
        }
        // 仅在临时库回放；与真实小时汇总共用记录路径。
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today) {
            verifyEventRecording(store: store, day: yesterday, base: base)
        }
        store.flush()
        let demo = HistoryReport.load(store: store, selection: .last7Days, now: now)
        check("近七天报告保留七个日期并找到可比时段", demo.slots.count == 7 && !demo.comparison.current.isEmpty)
        if let yesterday = demo.slots.dropLast().last {
            let detail = HistoryReport.load(store: store, selection: .day(yesterday.id), now: now)
            let hour = detail.slots[10].interval
            let apps = store.summary(from: hour.start, to: hour.end).apps
            let xcode = apps.first { $0.name == "Xcode" }
            let allDay = detail.summary.apps.first { $0.name == "Xcode" }
            check("七天 → 昨天 → 10 点：应用 CPU 时间只计所选小时", xcode != nil && (xcode?.cpuSeconds ?? 0) < (allDay?.cpuSeconds ?? 0))
            check("空白时段不会返回全天应用", store.summary(from: detail.slots[0].id, to: detail.slots[0].interval.end).apps.isEmpty)
        }
        let weekSummary = store.lastDays(7)
        check("乱序补录后汇总流量与逐小时累计一致", weekSummary.networkTotal == weekSummary.hourly.reduce(0) { $0 + $1.networkTotal })
        let weekDays = HistoryChartData.dailyTotals(hourly: weekSummary.hourly, metric: .network)
        info("近 7 天汇总：" + weekDays.map {
            "\(Calendar.current.component(.day, from: $0.date))日=\(String(format: "%.1f", $0.total / 1_048_576))MB"
        }.joined(separator: " "))
        check("近 7 天视图按天分成多根柱子（含今天）", weekDays.count >= 6, "\(weekDays.count) 天")

        // 英文渲染：切到英文再渲染一遍设置界面与历史窗口，确认切换后没有中文残留
        let previousLanguage = Localization.shared.language
        Localization.shared.language = .english
        check("切到英文后 LanguageStore 同步", LanguageStore.shared.current == .english)
        // 英文设置界面：注意 Preferences.init 会按存储的语言重置 Localization，
        // 所以要先建 Preferences、再设英文，否则渲染出来还是中文（踩过）
        let englishDefaults = UserDefaults(suiteName: "litestats-selftest-settings-en") ?? .standard
        englishDefaults.removePersistentDomain(forName: "litestats-selftest-settings-en")
        let englishPrefs = Preferences(defaults: englishDefaults)
        englishPrefs.leftIndicator = .cpu
        englishPrefs.rightIndicator = .temperature
        Localization.shared.language = .english
        let englishSettings = SettingsWindowController(preferences: englishPrefs, service: service,
                                                       onOpenHistory: {})
        englishSettings.present()
        pump(0.9)
        if let content = englishSettings.window?.contentView,
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            check("英文设置界面渲染出内容",
                  alphaCoverage(bitmap, region: CGRect(origin: .zero, size: content.bounds.size),
                                scale: 1, threshold: 128) > 0.3)
            dump(bitmap, suffix: "settings-en")
        }
        englishSettings.close()
        let englishController = HistoryWindowController(store: store)
        englishController.present()
        pump(0.8)
        if let englishContent = englishController.window?.contentView,
           let englishBitmap = englishContent.bitmapImageRepForCachingDisplay(in: englishContent.bounds) {
            englishContent.cacheDisplay(in: englishContent.bounds, to: englishBitmap)
            let scale = CGFloat(englishBitmap.pixelsWide) / max(englishContent.bounds.width, 1)
            let coverage = alphaCoverage(englishBitmap,
                                         region: CGRect(origin: .zero, size: englishContent.bounds.size),
                                         scale: scale, threshold: 128)
            check("英文历史窗口渲染出内容", coverage > 0.04, String(format: "覆盖率 %.1f%%", coverage * 100))
            dump(englishBitmap, suffix: "history-en")
        }
        englishController.close()
        Localization.shared.language = previousLanguage
        check("语言切换可还原", LanguageStore.shared.current == Localization.resolve(previousLanguage))

        // 窗口能渲染（无法点鼠标，只能离屏渲染确认它真的画出来了）
        let controller = HistoryWindowController(store: store)
        controller.present()
        pump(0.8)
        if let content = controller.window?.contentView,
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / max(content.bounds.width, 1)
            let coverage = alphaCoverage(bitmap, region: CGRect(origin: .zero, size: content.bounds.size),
                                        scale: scale, threshold: 128)
            // 注意：窗口内容视图本身是"透明底"（底色由 NSWindow 画），
            // 所以覆盖率天然很低，这里改为"有内容 + 内容铺满大半个窗口"。
            let ink = alphaBounds(bitmap, scale: scale, threshold: 40)
            info(String(format: "历史窗口离屏渲染 %d×%dpx 着色覆盖率 %.1f%% 内容范围 %@",
                        bitmap.pixelsWide, bitmap.pixelsHigh, coverage * 100,
                        ink.map { rect($0) } ?? "无"))
            check("历史统计窗口渲染出内容并铺满窗口",
                  coverage > 0.04 && (ink?.width ?? 0) > content.bounds.width * 0.7
                  && (ink?.height ?? 0) > content.bounds.height * 0.7,
                  "着色 \(String(format: "%.1f%%", coverage * 100)) 范围 \(ink.map { rect($0) } ?? "无")")
            dump(bitmap, suffix: "history")
            if let window = controller.window,
               let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: "r",
                                            charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15) {
                check("历史窗口保留 ⌘R 快捷刷新", window.performKeyEquivalent(with: event) && controller.eventUpdates.reportRevision == 1)
            }

            // 再渲染一张"近 7 天"的（每天负载视图：柱子按天、悬浮显示月日）
            let weekController = HistoryWindowController(store: store, initialSelection: .last7Days)
            weekController.present()
            pump(0.8)
            if let weekContent = weekController.window?.contentView,
               let weekBitmap = weekContent.bitmapImageRepForCachingDisplay(in: weekContent.bounds) {
                weekContent.cacheDisplay(in: weekContent.bounds, to: weekBitmap)
                let weekScale = CGFloat(weekBitmap.pixelsWide) / max(weekContent.bounds.width, 1)
                let weekCoverage = alphaCoverage(weekBitmap,
                                                 region: CGRect(origin: .zero, size: weekContent.bounds.size),
                                                 scale: weekScale, threshold: 128)
                check("近 7 天视图渲染出内容", weekCoverage > 0.04,
                      String(format: "覆盖率 %.1f%%", weekCoverage * 100))
                dump(weekBitmap, suffix: "history-week")
            }
            let eventWindow = HistoryWindowController(store: store, initialSelection: .last7Days, showEvents: true)
            eventWindow.present()
            pump(0.5)
            if let view = eventWindow.window?.contentView,
               let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: image)
                dump(image, suffix: "events")
            }
            eventWindow.close()
            weekController.close()
        } else {
            check("历史统计窗口离屏渲染可用", false, "contentView/bitmap 为 nil")
        }
        controller.close()
        pump(0.2)

        // 清空
        do {
            try store.resetAll()
            check("清空后存储归零", store.storageBytes == 0, "\(store.storageBytes) 字节")
            check("清空后汇总为空", store.today().cpuSeconds == 0 && store.today().apps.isEmpty)
        } catch {
            check("清空历史数据", false, String(describing: error))
        }
    }

    private static func verifyEventRecording(store: HistoryStore, day: Date, base: SystemSnapshot) {
        for hour in [10, 14, 16] {
            let start = day.addingTimeInterval(Double(hour * 3600 + 17 * 60))
            for i in 0...40 {
                let stamp = start.addingTimeInterval(Double(i))
                let high = (6..<(hour == 14 ? 21 : 30)).contains(i)
                let cpuLoad = high && hour != 14 ? 0.86 + Double((i * 7) % 12) / 100 : 0.14 + Double(i % 6) / 50
                let cpu = CPUStats(total: cpuLoad, user: cpuLoad, system: 0, idle: 1 - cpuLoad,
                                   perCore: [], coreCount: HistoryMetric.cores, load1: 0, load5: 0, load15: 0)
                let network = NetworkStats(download: high && hour == 14 ? 35_000_000 : 400_000,
                                           upload: 50_000, received: 0, sent: 0, interfaceName: nil, isConnected: true)
                let gpu = GPUStats(name: nil, utilization: high && hour == 16 ? 0.95 : 0.24,
                                   inUseMemory: nil, allocatedMemory: nil)
                let snapshot = SystemSnapshot(timestamp: stamp, cpu: cpu, memory: base.memory, gpu: gpu,
                                              network: network, disk: nil, uptime: Double(i), thermalState: .nominal,
                                              sampleIndex: i + 1)
                store.record(snapshot: snapshot, interval: 1)
                if i.isMultiple(of: 5) {
                    let apps = [AppUsageSample(name: "Xcode", path: nil, cpuSeconds: 23.5, memoryBytes: 2_500_000_000, networkIn: 0, networkOut: 0),
                                AppUsageSample(name: "Safari", path: nil, cpuSeconds: 1.2, memoryBytes: 3_000_000_000,
                                               networkIn: hour == 14 ? 160_000_000 : 1_200_000, networkOut: 250_000)]
                    store.record(appSamples: apps, at: stamp, cpuSince: stamp.addingTimeInterval(-5), networkSince: stamp.addingTimeInterval(-5))
                }
            }
        }
        let events = store.events(in: HistorySelection.day(day).range(now: Date()))
        check("异常事件按时间倒序，CPU 和 GPU 同期只生成一条", events.count == 3 && events.first?.signals == [.cpu, .gpu])
        guard let event = events.first else { return }
        check("事件持续时间不含前后上下文", event.end.timeIntervalSince(event.start) == 24 && event.status == .recovered)
        check("异常进程按指标分别归属", event.leaders[.cpu]?.name == "Xcode" && event.leaders[.network]?.name == "Safari")
        let content = NSHostingView(rootView: LoadEventDetail(event: event))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        if let image = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: image)
            check("异常现场可离屏绘制", image.pixelsWide >= 600 && image.pixelsHigh >= 300 && maxAlpha(image) > 200)
            dump(image, suffix: "event-detail")
        } else { check("异常现场可离屏绘制", false) }
    }

    /// 常驻指示条验证：几何（黑耳放得下指示条、不越界/不覆盖刘海）+ 真实绘制 + 展开后自动隐藏
    private static func verifyIndicators(geometry: ScreenGeometry, baseLayout: PanelLayout,
                                         service: MonitorService, prefs: Preferences) {
        let notch = geometry.notchRect
        guard notch.width > 1 else {
            info("缺口宽度异常，跳过指示条验证")
            return
        }

        // 回归断言：没选任何指标时，收起态必须一个像素都不画。
        // （之前 NotchIndicatorView 无条件按 collapsedLeftExtent 画黑耳，
        //   导致"没配指示条"时刘海两边各多出 26pt 黑边，看起来像被撑宽了。）
        let plain = NotchPanelController(layout: baseLayout, service: service)
        plain.hoverEnabled = false
        plain.applyIndicators(left: .none, right: .none)
        plain.start()
        pump(0.25)
        check("不选指标时不画黑耳", !plain.indicatorIsActive)
        if let bitmap = plain.renderContentBitmap() {
            let maxA = maxAlpha(bitmap)
            check("不选指标时收起态完全隐形（彻底藏进物理刘海）", maxA < 24, "最大 alpha=\(maxA)")
        }
        plain.stop()

        var layout = baseLayout
        layout.earWidth = 88
        layout.leftEarActive = true
        layout.rightEarActive = true
        let leftEar = layout.collapsedLeftEarRect
        let rightEar = layout.collapsedRightEarRect
        info("指示条布局：收起 frame=\(rect(layout.collapsedFrame)) 左耳=\(rect(leftEar)) 右耳=\(rect(rightEar))")

        check("两侧黑耳长度完全一致（与内容无关）", abs(leftEar.width - rightEar.width) < 0.5,
              "左 \(leftEar.width) vs 右 \(rightEar.width)")
        check("黑耳长度 = 设置值", abs(leftEar.width - layout.earWidth) < 0.5, "\(leftEar.width)")
        check("黑耳不侵占刘海区域",
              leftEar.maxX <= notch.minX - layout.collapsedFrame.minX + 0.5
              && rightEar.minX >= notch.maxX - layout.collapsedFrame.minX - 0.5)
        check("收起热区比刘海宽出指示条部分",
              layout.collapsedFrame.width > notch.width + layout.earWidth)
        check("展开 frame 仍完整包含收起 frame", layout.expandedFrame.contains(layout.collapsedFrame))

        // 先采一拍，让指示条渲染出真实数值（不然预览里只有 "CPU —"）
        service.start()
        pump(1.4)

        let controller = NotchPanelController(layout: layout, service: service)
        controller.hoverEnabled = false
        controller.applyIndicators(left: .cpu, right: .network)
        controller.updateIndicator(service.snapshot)
        controller.start()
        pump(0.25)

        check("指示条已激活", controller.indicatorIsActive)
        check("收起态耳朵完全伸出（earProgress = 1）", controller.indicatorEarProgress > 0.99,
              "\(controller.indicatorEarProgress)")
        check("指示条布局下窗口 frame 正确",
              nearlyEqual(controller.windowFrame, layout.collapsedFrame), rect(controller.windowFrame))

        if let bitmap = controller.renderContentBitmap() {
            let scale = CGFloat(bitmap.pixelsWide) / max(layout.collapsedFrame.width, 1)
            // 窗口内左上原点坐标：黑耳贴顶，x 与左下原点一致
            let leftPoint = CGPoint(x: leftEar.midX, y: leftEar.height / 2)
            let rightPoint = CGPoint(x: rightEar.midX, y: rightEar.height / 2)
            let notchPoint = CGPoint(x: layout.collapsedFrame.width / 2, y: layout.collapsedFrame.height / 2)
            if geometry.hasPhysicalNotch {
                let y = layout.indicatorHeight - 0.5 / scale
                check("左右耳最底一行像素不透底", [leftEar.midX, rightEar.midX].allSatisfy {
                    alphaAt(bitmap, point: CGPoint(x: $0, y: y), scale: scale) >= 254
                }, "高度 \(layout.indicatorHeight)pt / \(layout.indicatorHeight * scale)px")
                check("黑耳默认补偿一像素且不越过菜单栏", layout.indicatorHeight <= layout.bandHeight && (layout.indicatorHeight - notch.height) * scale <= 1.01)
                var trimmed = layout; trimmed.earHeightAdjustment = -1
                controller.applyLayout(trimmed)
                pump(0.05)
                if let shorter = controller.renderContentBitmap() {
                    check("黑耳实时缩短一像素，底下无残边", [leftEar.midX, rightEar.midX].allSatisfy {
                        alphaAt(shorter, point: CGPoint(x: $0, y: y), scale: scale) < 2
                        && alphaAt(shorter, point: CGPoint(x: $0, y: y - 1 / scale), scale: scale) >= 254
                    })
                }
                controller.applyLayout(layout)
            }
            let leftAlpha = alphaAt(bitmap, point: leftPoint, scale: scale)
            let rightAlpha = alphaAt(bitmap, point: rightPoint, scale: scale)
            let notchAlpha = alphaAt(bitmap, point: notchPoint, scale: scale)
            let leftCover = alphaCoverage(bitmap, region: CGRect(x: 0, y: 0, width: leftEar.width, height: leftEar.height), scale: scale)
            let rightCover = alphaCoverage(bitmap, region: CGRect(x: rightEar.minX, y: 0, width: rightEar.width, height: rightEar.height), scale: scale)

            info(String(format: "指示条离屏渲染：左耳覆盖率 %.1f%%（alpha=%d）右耳覆盖率 %.1f%%（alpha=%d）刘海区 alpha=%d",
                        leftCover * 100, leftAlpha, rightCover * 100, rightAlpha, notchAlpha))
            check("左耳已绘制出指示条", leftCover > 0.80)
            check("右耳已绘制出指示条", rightCover > 0.80)
            check("刘海正上方保持透明（没有画成整条黑带）", notchAlpha < 24, "alpha=\(notchAlpha)")
            if geometry.hasPhysicalNotch {
                let joinWidth = min(12, notch.height / 2, notch.width / 4)
                let seams = [leftEar.maxX, rightEar.minX - joinWidth]
                check("左右耳与刘海交界整段不透底", seams.allSatisfy { x in
                    let strip = CGRect(x: x, y: 0, width: joinWidth, height: notch.height)
                    return alphaCoverage(bitmap, region: strip, scale: scale, threshold: 254) == 1
                })
            }
            dump(bitmap, suffix: "indicators")

        // 无刘海屏的圆槽：真的渲染一张图出来（收起态长什么样全靠它）
        if let geometry = ScreenGeometry.resolve() {
            var slotGeometry = geometry
            slotGeometry = ScreenGeometry(displayID: 99, name: "合成屏",
                                          screenFrame: geometry.screenFrame,
                                          visibleFrame: geometry.visibleFrame,
                                          menuBarHeight: geometry.menuBarHeight,
                                          notchRect: ScreenGeometry.syntheticSlot(
                                            screenFrame: geometry.screenFrame,
                                            menuBarHeight: geometry.menuBarHeight),
                                          hasPhysicalNotch: false,
                                          backingScale: geometry.backingScale)
            let slotLayout = AppDelegate.standardLayout(geometry: slotGeometry, preferences: prefs)
            let slotView = NotchIndicatorView(frame: CGRect(origin: .zero, size: slotLayout.collapsedFrame.size))
            slotView.configure(layout: slotLayout, leftMetric: prefs.leftIndicator, rightMetric: prefs.rightIndicator)
            slotView.update(snapshot: service.snapshot)
            let slotWindow = NSWindow(contentRect: slotLayout.collapsedFrame, styleMask: [.borderless],
                                      backing: .buffered, defer: false)
            slotWindow.contentView = slotView
            slotView.setEarProgress(1, animated: false, duration: 0)
            slotView.display()
            // 再渲染一张"圆槽长成面板之后"的样子：不应该再看到圆槽压在面板上
            let slotController = NotchPanelController(layout: slotLayout, service: service)
            slotController.forceState(.expanded, animated: false)
            slotController.setMorphProgressForTest(1)
            pump(0.2)
            if let bitmap = slotController.renderContentBitmap() {
                dump(bitmap, suffix: "slot-expanded")
                // 展开完成时，窗口顶部（菜单栏带）里除了岛颈不该再有别的黑色块
                let bandBottom = slotLayout.bandHeight
                let scale = CGFloat(bitmap.pixelsWide) / max(slotLayout.expandedFrame.width, 1)
                let abovePanel = CGRect(x: 0, y: 0, width: slotLayout.expandedFrame.width,
                                        height: max(1, bandBottom - 1))
                let coverage = alphaCoverage(bitmap, region: abovePanel, scale: scale, threshold: 200)
                info(String(format: "展开后菜单栏带内的绘制覆盖率 %.1f%%（岛颈宽度 %.0fpt / 窗口 %.0fpt）",
                            coverage * 100, slotLayout.slotRect.width, slotLayout.expandedFrame.width))
                check("展开后圆槽不再单独存在（菜单栏带内只剩岛颈那一条）",
                      coverage < 0.35, String(format: "覆盖率 %.1f%%", coverage * 100))
            }
            slotController.stop()

            // 只配一侧时的圆槽：早期版本表情画在整颗圆槽正中、指标画在自己那段正中，
            // 两者会压在一起（用户反馈）。这里专门渲染并检查"表情与指标不重叠"。
            var leftOnlyLayout = slotLayout
            leftOnlyLayout.rightEarActive = false
            leftOnlyLayout.leftEarActive = true
            let leftOnlyView = NotchIndicatorView(frame: CGRect(origin: .zero,
                                                                size: leftOnlyLayout.collapsedFrame.size))
            let leftOnlyWindow = NSWindow(contentRect: leftOnlyLayout.collapsedFrame,
                                          styleMask: [.borderless], backing: .buffered, defer: false)
            leftOnlyWindow.contentView = leftOnlyView
            leftOnlyView.configure(layout: leftOnlyLayout, leftMetric: .cpu, rightMetric: .none)
            leftOnlyView.update(snapshot: service.snapshot)
            leftOnlyView.setEarProgress(1, animated: false, duration: 0)
            leftOnlyView.display()
            if let bitmap = leftOnlyView.bitmapImageRepForCachingDisplay(in: leftOnlyView.bounds) {
                leftOnlyView.cacheDisplay(in: leftOnlyView.bounds, to: bitmap)
                dump(bitmap, suffix: "slot-leftonly")
                // 判据：整颗圆槽里"亮像素"的列应当分成**两段**（左边指标文字、右边表情），
                // 中间有明显间隙。表情若被画在整颗圆槽正中（旧实现），两段会粘成一段。
                let scale = CGFloat(bitmap.pixelsWide) / max(leftOnlyLayout.collapsedFrame.width, 1)
                var bright: [Bool] = []
                if let data = bitmap.bitmapData {
                    let spp = max(bitmap.samplesPerPixel, 1)
                    let alpha = alphaIndex(bitmap) ?? (spp - 1)
                    for x in 0..<bitmap.pixelsWide {
                        var isBright = false
                        for y in 0..<bitmap.pixelsHigh {
                            let pixel = data + y * bitmap.bytesPerRow + x * spp
                            guard Int(pixel[alpha]) > 128 else { continue }
                            if (Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / 3 > 110 { isBright = true; break }
                        }
                        bright.append(isBright)
                    }
                }
                // 亮列分段（"CPU 0%" 的每个字形都是一段，所以不能用段数当判据）
                var runs: [(Int, Int)] = []
                var runStart: Int? = nil
                var gap = 0
                for (x, on) in bright.enumerated() {
                    if on {
                        if runStart == nil { runStart = x }
                        gap = 0
                    } else if let s0 = runStart {
                        gap += 1
                        if gap > 2 {
                            runs.append((s0, x - gap))
                            runStart = nil
                            gap = 0
                        }
                    }
                }
                if let s0 = runStart { runs.append((s0, bright.count - 1)) }
                // 判据：最右边那一段是表情，它与左边文字簇之间必须留出足够间隙。
                // 旧实现把表情画在整颗圆槽正中，会直接落进文字簇里，这个间隙就没了。
                let gapBeforeFace = runs.count >= 2 ? runs[runs.count - 1].0 - runs[runs.count - 2].1 : 0
                info("单侧圆槽：亮列 \(runs.count) 段，表情前间隙 \(gapBeforeFace)px（=\(Int(Double(gapBeforeFace) / Double(scale)))pt，scale \(scale)）")
                check("单侧圆槽：表情与左边指标之间留有间隙（不会叠在一起）",
                      runs.count >= 2 && Double(gapBeforeFace) / Double(scale) >= 8,
                      "间隙 \(Int(Double(gapBeforeFace) / Double(scale)))pt")
                info("单侧圆槽宽度 \(Int(leftOnlyLayout.slotRect.width))pt（左 \(Int(leftOnlyLayout.slotLeftWidth)) + 中 \(Int(leftOnlyLayout.slotCenterWidth))）")
            }

            // 另渲染一张"两边都没配指标"的最小圆槽（只有表情）
            var minimalPrefsLayout = slotLayout
            minimalPrefsLayout.leftEarActive = false
            minimalPrefsLayout.rightEarActive = false
            let minimalView = NotchIndicatorView(frame: CGRect(origin: .zero,
                                                               size: minimalPrefsLayout.collapsedFrame.size))
            // 必须挂进窗口：绘制时要用 window.frame 把全局坐标换算成窗口内坐标
            let minimalWindow = NSWindow(contentRect: minimalPrefsLayout.collapsedFrame,
                                         styleMask: [.borderless], backing: .buffered, defer: false)
            minimalWindow.contentView = minimalView
            minimalView.configure(layout: minimalPrefsLayout, leftMetric: .none, rightMetric: .none)
            minimalView.update(snapshot: service.snapshot)
            minimalView.setEarProgress(1, animated: false, duration: 0)
            minimalView.display()
            if let bitmap = minimalView.bitmapImageRepForCachingDisplay(in: minimalView.bounds) {
                minimalView.cacheDisplay(in: minimalView.bounds, to: bitmap)
                let coverage = alphaCoverage(bitmap,
                                             region: CGRect(origin: .zero, size: minimalPrefsLayout.collapsedFrame.size),
                                             scale: 1)
                check("最小圆槽（只有表情）也渲染出内容", coverage > 0.3,
                      String(format: "%.0f×%.0fpt 覆盖率 %.1f%%",
                             minimalPrefsLayout.collapsedFrame.width,
                             minimalPrefsLayout.collapsedFrame.height, coverage * 100))
                dump(bitmap, suffix: "slot-min")
            }

            if let bitmap = slotView.bitmapImageRepForCachingDisplay(in: slotView.bounds) {
                slotView.cacheDisplay(in: slotView.bounds, to: bitmap)
                let coverage = alphaCoverage(bitmap,
                                             region: CGRect(origin: .zero, size: slotLayout.collapsedFrame.size),
                                             scale: 1)
                check("圆槽渲染出内容", coverage > 0.4, String(format: "覆盖率 %.1f%%", coverage * 100))
                dump(bitmap, suffix: "slot")
            }
        }
        } else {
            check("指示条离屏渲染可用", false, "bitmapImageRepForCachingDisplay 返回 nil")
        }

        controller.forceState(.expanded, animated: false)
        pump(0.45)
        check("展开后耳朵完全收进刘海（earProgress = 0）", controller.indicatorEarProgress < 0.01,
              "\(controller.indicatorEarProgress)")
        check("展开态岛颈宽度 = 物理刘海宽度（不多露任何耳朵）",
              abs(layout.tabRect.width - notch.width) < 0.5,
              "岛颈 \(layout.tabRect.width) vs 刘海 \(notch.width)")
        if let bitmap = controller.renderContentBitmap() {
            // 只检查顶部菜单栏带里的耳朵区域：面板体本身当然是有内容的，
            // 而且它的阴影（alpha≈38）会落进这一带，所以用高阈值只认"实心黑耳"。
            let scale = CGFloat(bitmap.pixelsWide) / max(layout.expandedFrame.width, 1)
            // 探测区高度要停在菜单栏带内部：带的最底一行正好是面板体顶边的 1px 描边，
            // 那属于正常内容，不是"残留的耳朵"。
            let earBand = CGRect(x: 0, y: 0, width: layout.collapsedLeftEarRect.width,
                                 height: max(4, layout.bandHeight - 4))
            let ear = alphaBounds(bitmap, region: earBand, scale: scale, threshold: 200)
            check("展开态耳朵区域不再绘制任何东西", ear == nil,
                  ear.map { rect($0) } ?? "无内容")
        }
        controller.stop()

        verifyEarAnimation(geometry: geometry, layout: layout, service: service)
    }

    /// 耳朵伸缩动画验证：展开时左右耳必须**逐渐收进刘海**，收起时再长回来。
    private static func verifyEarAnimation(geometry: ScreenGeometry, layout: PanelLayout,
                                           service: MonitorService) {
        let controller = NotchPanelController(layout: layout, service: service)
        controller.hoverEnabled = false
        controller.applyIndicators(left: .cpu, right: .cpu)
        controller.start()
        pump(0.3)

        func renderedEarWidth() -> CGFloat {
            guard let bitmap = controller.renderContentBitmap(indicatorOnly: true) else { return -1 }
            let frame = controller.windowFrame
            let scale = CGFloat(bitmap.pixelsWide) / max(frame.width, 1)
            let left = geometry.notchRect.minX - frame.minX
            let probe = CGRect(x: left - layout.earWidth, y: 0, width: layout.earWidth, height: layout.bandHeight)
            guard let bounds = alphaBounds(bitmap, region: probe, scale: scale, threshold: 200) else { return 0 }
            return bounds.width
        }

        let full = renderedEarWidth()
        check("收起态耳朵宽度 ≈ 配置值", abs(full - layout.earWidth) < 6,
              "实测 \(full) vs 配置 \(layout.earWidth)")

        // 量的不只是宽度，还有它相对刘海的位置：
        // 内边缘必须钉在刘海边缘（固定），收缩时**外边缘**往里收。
        func renderedEarBox() -> CGRect? {
            guard let bitmap = controller.renderContentBitmap(indicatorOnly: true) else { return nil }
            let frame = controller.windowFrame
            let scale = CGFloat(bitmap.pixelsWide) / max(frame.width, 1)
            let notchLeft = geometry.notchRect.minX - frame.minX
            // 测到背景实际结束位置，而不是把探测区边界误认成锚点。
            let startX = max(0, notchLeft - layout.earWidth - 6)
            let probe = CGRect(x: startX, y: 0, width: notchLeft + geometry.notchRect.width / 2 - startX,
                               height: max(4, layout.bandHeight - 4))
            return alphaBounds(bitmap, region: probe, scale: scale, threshold: 200)
        }
        let overlap = min(layout.indicatorHeight / 2, geometry.notchRect.width / 4)
        if let box = renderedEarBox() {
            let notchLeft = geometry.notchRect.minX - controller.windowFrame.minX
            check("收起态左耳内边缘贴在刘海左边缘（锚点正确）",
                  abs(box.maxX - notchLeft - overlap) < 2, "内边缘 \(Int(box.maxX)) vs 刘海 \(Int(notchLeft))")
        }

        // 展开：采样耳朵宽度，必须是"逐渐收进去"而不是瞬间消失
        controller.forceState(.expanded, animated: true)
        var shrinking: [CGFloat] = []
        let start = Date()
        var timeline: [String] = []
        for _ in 0..<12 {
            pump(0.04)
            let w = renderedEarWidth()
            shrinking.append(w)
            timeline.append(String(format: "%.0fms:%d", Date().timeIntervalSince(start) * 1000, Int(w)))
        }
        info("耳朵收起时间线 \(timeline.joined(separator: " "))")
        let intermediates = shrinking.filter { $0 > 4 && $0 < full - 6 }
        check("展开时耳朵是逐渐收进去的（有中间宽度）", intermediates.count >= 2,
              "中间宽度 \(intermediates.count) 个：\(intermediates.map { Int($0) })")

        // 关键回归断言：整个收缩过程中，内边缘必须始终贴住刘海边缘（不动），
        // 否则黑耳是"朝屏幕外缩走"，方向就反了。
        var innerEdges: [CGFloat] = []
        controller.setIndicatorEarProgressForTest(1)
        pump(0.15)
        for progress in [CGFloat(1.0), 0.75, 0.5, 0.25] {
            controller.setIndicatorEarProgressForTest(progress)
            pump(0.06)
            if let box = renderedEarBox() {
                let notchLeft = geometry.notchRect.minX - controller.windowFrame.minX
                innerEdges.append(box.maxX - notchLeft)
            }
        }
        info("各进度下「内边缘 - 刘海边缘」的偏差：\(innerEdges.map { Int($0) })")
        let spread = (innerEdges.max() ?? 0) - (innerEdges.min() ?? 0)
        check("收缩全程内边缘不移动（钉在刘海边缘，不会朝屏幕外缩）",
              innerEdges.count == 4 && spread <= 2 && innerEdges.allSatisfy { abs($0 - overlap) < 2 },
              "偏差 \(innerEdges.map { Int($0) })，波动 \(Int(spread))")
        check("展开结束时耳朵已完全收起", (shrinking.last ?? 99) < 6, "末值 \(shrinking.last ?? -1)")

        // 收起：耳朵要长回来
        controller.forceState(.collapsed, animated: true)
        pump(0.6)
        let regrown = renderedEarWidth()
        check("收起后耳朵长回原长度", abs(regrown - layout.earWidth) < 6,
              "实测 \(regrown) vs 配置 \(layout.earWidth)")
        controller.stop()
    }

    private static func pump(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    // No real logs, network requests, user settings or Keychain items in this fixture.
    private static func verifyAI(service: MonitorService, geometry: ScreenGeometry) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(), day = HistorySelection.today.range(now: now)
        var codex = AIAccount(tool: .codex), dsh = AIAccount(tool: .dsh)
        codex.checkBalance = true; dsh.checkBalance = true
        codex.currency = "CNY"
        check("DSH 官方余额地址固定", !dsh.usesPlugin && dsh.keyEndpoint == "https://api.deepseek.com")
        var legacy = dsh
        legacy.useOfficialAPI = nil
        let saved = try? JSONEncoder().encode(legacy)
        let old = saved.flatMap { try? JSONDecoder().decode(AIAccount.self, from: $0) }
        check("旧 DSH 设置沿用插件", old?.usesPlugin == true)
        codex.rates = ["*": AIPrice(input: 4, cached: 1, output: 12)]
        do {
            let db = try AIUsageStore(directory: directory)
            var events: [AIUsageEvent] = []
            for n in 0..<15 {
                let model = n % 3 == 0 ? "Model A" : "Model B"
                let date = day.start.addingTimeInterval(Double(n) * 3600)
                events.append(AIUsageEvent(id: String(n), tool: "codex", model: model, date: date,
                    input: Int64(7_000 * n), output: Int64((n % 4) * 5_000), cached: 23_000))
            }
            try db.insert(events)
            let report = try db.report(tool: "codex", range: day, rates: codex.rates, deepSeek: false)
            let unpriced = try db.report(tool: "codex", range: day, rates: [:], deepSeek: false)
            let a = AISummary(today: unpriced.total, balance: AIBalance(amount: 86, currency: "CNY", date: now), sampledSpend: Decimal(362) / 100)
            check("面板消费去掉符号与估算前缀", codex.money(a.panelSpend) == "¥3.62" && dsh.money(report.total.estimate) == "¥4.54")
            let b = AISummary(today: report.total, balance: AIBalance(amount: 32, currency: "CNY", date: now))
            let monitor = AIMonitor(collector: AICollector(directory: directory), accounts: [codex, dsh], summaries: [codex.id: a, dsh.id: b])
            let base = AppDelegate.standardLayout(geometry: geometry)
            let extended = AppDelegate.standardLayout(geometry: geometry, aiRows: monitor.visible.count)
            check("AI 两行扩展正文，不改变收起态", extended.bodyHeight > base.bodyHeight && extended.collapsedFrame == base.collapsedFrame)
            let metrics = MetricsContent(service: service, aiMonitor: monitor).foregroundStyle(.white).background(Color.black)
            let history = AIHistoryView(range: day, initialAccountID: codex.id, selection: .today, monitor: monitor)
                .frame(width: 720, height: 590).background(WindowLayout.canvas)
            func render<V: View>(_ view: V, _ label: String) {
                let content = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: content.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = content
                pump(0.35)
                content.layoutSubtreeIfNeeded()
                guard let image = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { check(label, false); return }
                content.cacheDisplay(in: content.bounds, to: image)
                check(label, image.pixelsWide >= 400 && image.pixelsHigh >= 300 && maxAlpha(image) > 200)
                dump(image, suffix: label)
            }
            render(metrics, "ai-panel")
            render(history, "ai-history")
            let settings = VStack(alignment: .leading, spacing: 24) { AISettingsView(monitor: monitor) }
                .padding(24).frame(width: 596).background(WindowLayout.canvas).toggleStyle(.switch)
            render(settings, "ai-settings")
            render(AIAccountEditor(initial: dsh).background(WindowLayout.canvas), "ai-account")
            let store = try HistoryStore(directory: directory.appending(path: "History"))
            let quarter = HistorySelection.custom(start: Calendar.current.date(byAdding: .month, value: -3, to: now)!, end: now)
            let picker = HistoryCalendarPicker(store: store, range: quarter.range(now: now), metric: nil) { _ in }
            render(picker.frame(width: 400, height: 450).background(WindowLayout.canvas), "history-range")
        } catch { check("AI 离屏渲染", false, error.localizedDescription) }
    }

    private static func dumpPathArgument() -> String? {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--dump-render"), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func dump(_ bitmap: NSBitmapImageRep, suffix: String) {
        guard let path = dumpPathArgument() else { return }
        let url = URL(fileURLWithPath: path)
        let base = url.deletingPathExtension().lastPathComponent
        let target = url.deletingLastPathComponent()
            .appendingPathComponent("\(base)-\(suffix)")
            .appendingPathExtension("png")
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: target)
        info("已导出渲染结果：\(target.path)")
    }

    // MARK: - 位图取样

    /// 设置界面验证：能打开、能渲染出内容、关闭后释放。
    /// （无法用鼠标点，所以用离屏渲染确认它真的画出来了）
    private static func verifySettingsWindow(service: MonitorService) {
        let suite = "dev.litestats.selftest"
        guard let defaults = UserDefaults(suiteName: suite) else {
            check("设置界面：可创建独立偏好域", false)
            return
        }
        defaults.removePersistentDomain(forName: suite)
        let preferences = Preferences(defaults: defaults)
        preferences.leftIndicator = .cpu
        preferences.rightIndicator = .temperature
        preferences.earWidth = 104

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = Workspace(directory: root, defaults: defaults)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = SettingsWindowController(preferences: preferences, service: service, workspace: workspace,
                                                  onOpenHistory: {})
        controller.present()
        pump(0.8)

        guard let window = controller.window, let content = window.contentView else {
            check("设置窗口可以打开", false, "window/contentView 为 nil")
            return
        }
        check("设置窗口可以打开", window.isVisible)
        check("设置窗口标题正确", window.title == "LiteStats " + L("settings.title"), window.title)

        if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / max(content.bounds.width, 1)
            let whole = CGRect(origin: .zero, size: content.bounds.size)
            let coverage = alphaCoverage(bitmap, region: whole, scale: scale, threshold: 128)
            info(String(format: "设置界面离屏渲染 %d×%dpx 覆盖率 %.1f%%",
                        bitmap.pixelsWide, bitmap.pixelsHigh, coverage * 100))
            check("设置界面渲染出内容（覆盖率 > 85%）", coverage > 0.85,
                  String(format: "%.1f%%", coverage * 100))
            dump(bitmap, suffix: "settings")
        } else {
            check("设置界面离屏渲染可用", false, "bitmapImageRepForCachingDisplay 返回 nil")
        }

        // 偏好改动要能落盘（用独立 suite，不污染真实设置）
        let reread = Preferences(defaults: defaults)
        check("设置项可持久化", reread.leftIndicator == .cpu && reread.rightIndicator == .temperature
              && abs(reread.earWidth - 104) < 0.01,
              "左=\(reread.leftIndicator.rawValue) 右=\(reread.rightIndicator.rawValue) 耳长=\(reread.earWidth)")

        window.close()
        pump(0.2)
        defaults.removePersistentDomain(forName: suite)
    }

    private static func alphaIndex(_ bitmap: NSBitmapImageRep) -> Int? {
        guard bitmap.hasAlpha else { return nil }
        return bitmap.bitmapFormat.contains(.alphaFirst) ? 0 : max(bitmap.samplesPerPixel, 1) - 1
    }

    /// `point` 为窗口内左上原点的点坐标
    private static func alphaAt(_ bitmap: NSBitmapImageRep, point: CGPoint, scale: CGFloat) -> Int {
        guard let data = bitmap.bitmapData, let index = alphaIndex(bitmap) else { return bitmap.hasAlpha ? 0 : 255 }
        let x = Int(point.x * scale)
        let y = Int(point.y * scale)
        guard x >= 0, y >= 0, x < bitmap.pixelsWide, y < bitmap.pixelsHigh else { return 0 }
        let row = data + y * bitmap.bytesPerRow
        return Int(row[x * max(bitmap.samplesPerPixel, 1) + index])
    }

    /// 区域内"接近不透明"的像素占比（阈值 200，用来排除阴影与半透明羽化）
    private static func alphaCoverage(_ bitmap: NSBitmapImageRep, region: CGRect, scale: CGFloat,
                                      threshold: UInt8 = 200) -> Double {
        guard let data = bitmap.bitmapData, let index = alphaIndex(bitmap) else { return 0 }
        let spp = max(bitmap.samplesPerPixel, 1)
        let minX = max(0, Int(region.minX * scale))
        let maxX = min(bitmap.pixelsWide, Int(region.maxX * scale))
        let minY = max(0, Int(region.minY * scale))
        let maxY = min(bitmap.pixelsHigh, Int(region.maxY * scale))
        guard maxX > minX, maxY > minY else { return 0 }
        var opaque = 0
        var total = 0
        for y in minY..<maxY {
            let row = data + y * bitmap.bytesPerRow
            for x in minX..<maxX {
                total += 1
                if row[x * spp + index] >= threshold { opaque += 1 }
            }
        }
        return total == 0 ? 0 : Double(opaque) / Double(total)
    }

    /// 非透明像素的包围盒（窗口内左上原点、点坐标）。用于判断"画出来的东西长到多大了"
    private static func alphaBounds(_ bitmap: NSBitmapImageRep, region: CGRect? = nil, scale: CGFloat,
                                    threshold: UInt8 = 40) -> CGRect? {
        guard let data = bitmap.bitmapData, let index = alphaIndex(bitmap) else { return nil }
        let spp = max(bitmap.samplesPerPixel, 1)
        let x0 = max(0, Int((region?.minX ?? 0) * scale))
        let x1 = min(bitmap.pixelsWide, Int((region?.maxX ?? CGFloat(bitmap.pixelsWide)) * scale))
        let y0 = max(0, Int((region?.minY ?? 0) * scale))
        let y1 = min(bitmap.pixelsHigh, Int((region?.maxY ?? CGFloat(bitmap.pixelsHigh)) * scale))
        var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
        for y in y0..<max(y0, y1) {
            let row = data + y * bitmap.bytesPerRow
            for x in x0..<max(x0, x1) where row[x * spp + index] >= threshold {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY, scale > 0 else { return nil }
        return CGRect(x: CGFloat(minX) / scale, y: CGFloat(minY) / scale,
                      width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale)
    }

    private static func maxAlpha(_ bitmap: NSBitmapImageRep) -> Int {
        guard let data = bitmap.bitmapData, let index = alphaIndex(bitmap) else { return bitmap.hasAlpha ? 0 : 255 }
        let spp = max(bitmap.samplesPerPixel, 1)
        var maximum = 0
        for y in 0..<bitmap.pixelsHigh {
            let row = data + y * bitmap.bytesPerRow
            for x in 0..<bitmap.pixelsWide {
                maximum = max(maximum, Int(row[x * spp + index]))
            }
        }
        return maximum
    }
}
