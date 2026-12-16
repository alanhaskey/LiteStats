# LiteStats 架构

macOS 原生轻量系统监控。信息锚定在 MacBook 刘海（灵动岛）区域，鼠标悬浮刘海时展开面板。

## 0. 为什么要自己做

Stats 这类工具常驻开销较大（多进程、多定时器、每指标独立轮询）且不可裁剪。LiteStats 的取舍：

| 目标 | 做法 |
| --- | --- |
| 低常驻开销 | 单一定时器（默认 1 Hz）+ 单后台串行队列；IOKit 句柄缓存；GPU 隔拍采样 |
| 无 Dock 图标 | `LSUIElement = true` + `NSApp.setActivationPolicy(.accessory)` |
| UI 只在需要时渲染 | 收起态只做几何命中判定；展开时才渲染 SwiftUI 视图树 |
| 不干扰菜单栏 | 展开面板位于菜单栏下方，不覆盖菜单项 |

## 1. 本机环境事实（实测）

- MacBook Pro `Mac17,9`，Apple M5 Pro（15 逻辑核心），24 GB 统一内存，macOS 27.0.1 (26A434)。
- 只有 Command Line Tools，**没有完整 Xcode** → 不能用 `xcodebuild`/`.xcodeproj`，全部走 SPM。
- SwiftPM 的 `sandbox-exec` 在本环境不可用 → 所有命令需加 `--disable-sandbox`。
- `~/Library/...` 在受限环境下可能不可写 → 用 `--scratch-path .build`（包内）。
- 屏幕：1800×1169 pt，`safeAreaInsets.top = 38`，
  `auxiliaryTopLeftArea = (0, 1131, 790, 38)`，`auxiliaryTopRightArea = (1010, 1131, 790, 38)`
  → **刘海矩形 = (790, 1131, 220, 38)**（AppKit 全局坐标，原点左下）。
- 屏幕录制权限未授予 → 不能用 `screencapture` 做视觉验证，改用「几何自检 + 真实运行指标 + 人工确认」。

## 2. 目录与职责

```
Package.swift                 # 唯一构建清单，由 Lead 维护
Sources/LiteStatsCore/        # 传感器层（core-agent 负责）：纯数据 + 系统调用，禁止 import AppKit/SwiftUI
Sources/LiteStatsProbe/       # 无头探针 CLI（core-agent 负责）：验证真实数值
Tests/LiteStatsCoreTests/     # 纯函数单测（core-agent 负责）
Sources/LiteStats/            # 应用层（Lead 负责）：AppKit 窗口 + SwiftUI 面板
docs/architecture.md          # 本文件
scripts/build-app.sh          # 组装 .app
```

## 3. LiteStatsCore 公开接口（**已冻结**，签名不得改动）

```swift
public struct MonitorConfiguration: Sendable {
    public var gpuRefreshEveryNTicks: Int   // 默认 2
    public var includeDisk: Bool            // 默认 true
    public init(gpuRefreshEveryNTicks: Int = 2, includeDisk: Bool = true)
}

public struct CPUStats: Sendable, Equatable {
    public let total, user, system, idle: Double        // 0...1
    public let perCore: [Double]                        // count == coreCount
    public let coreCount: Int
    public let load1, load5, load15: Double
}

public struct MemoryStats: Sendable, Equatable {
    public let total, used, free, active, inactive, wired, compressed, cached: UInt64
    public let swapTotal, swapUsed: UInt64
    public var usage: Double { get }
}

public struct GPUStats: Sendable, Equatable {
    public let name: String?
    public let utilization: Double?          // nil = 取不到
    public let inUseMemory: UInt64?
    public let allocatedMemory: UInt64?
}

public struct NetworkStats: Sendable, Equatable {
    public let download, upload: Double      // bytes/sec
    public let received, sent: UInt64        // 累计
    public let interfaceName: String?
    public let isConnected: Bool
}

public struct DiskStats: Sendable, Equatable {
    public let total, free, used: UInt64
    public var usage: Double { get }
}

public struct SystemSnapshot: Sendable {
    public let timestamp: Date
    public let cpu: CPUStats
    public let memory: MemoryStats
    public let gpu: GPUStats
    public let network: NetworkStats
    public let disk: DiskStats?
    public let uptime: TimeInterval         // 自启动至采样，包含睡眠
    public var bootDate: Date { get }
    public let awakeTime: TimeInterval      // 不含睡眠，计算采样间隔
    public let thermalState: ProcessInfo.ThermalState
    public let sampleIndex: Int              // 0 = 基线采样
}

public enum CPUUsageMath {
    public static func compute(previous: [UInt32], current: [UInt32], coreCount: Int)
        -> (total: Double, user: Double, system: Double, idle: Double, perCore: [Double])
}

public enum NetworkRateMath {
    public static func bytesPerSecond(previous: UInt64, current: UInt64, interval: TimeInterval) -> Double
}

public final class SystemMonitor: @unchecked Sendable {
    public init(configuration: MonitorConfiguration = .init())
    public var configuration: MonitorConfiguration { get set }
    public var coreCount: Int { get }
    public func sample() -> SystemSnapshot   // 线程安全；首次调用返回基线（增量=0）
    public func reset()
}
```

约定：
- `sample()` 可在任意线程调用；内部状态用锁保护。
- 取不到的指标用 `nil` / 0，**不要抛错**，不要阻塞超过 ~10 ms。
- 不做定时器：调度由应用层负责（核心层只提供「被调用一次 = 采样一次」）。
- 不依赖 AppKit/SwiftUI/Foundation 之外的第三方库。

## 4. 传感器实现选型（已实测可用）

| 指标 | API | 备注 |
| --- | --- | --- |
| CPU 总体/每核心 | `host_processor_info(PROCESSOR_CPU_LOAD_INFO)` | 15 核 tick 数组，需 `vm_deallocate` |
| 负载 | `sysctl vm.loadavg` / `getloadavg()` | |
| 内存 | `host_statistics64(HOST_VM_INFO64)` + `host_page_size` | `used = active + wired + compressed` |
| Swap | `sysctl vm.swapusage` | |
| GPU | `IOServiceMatching("IOAccelerator")` → `PerformanceStatistics["Device Utilization %"]` | 实测 `AGXAcceleratorG17X`，**缓存句柄**，别每拍全量枚举 |
| 网络 | `getifaddrs` + `if_data`（`AF_LINK`） | 主接口优先用 `SCDynamicStore` 的 `State:/Network/Global/IPv4 → PrimaryInterface`，避免 utun/bridge 重复计数 |
| 磁盘 | `statfs("/")` | `f_blocks/f_bavail × f_bsize` |
| 开机时长 | `kern.boottime` | 采样时间减内核启动时间，包含睡眠；读取失败退回 `CLOCK_MONOTONIC` |
| 清醒时长/热状态 | `ProcessInfo` | `systemUptime` 用于历史积分，不作为已开机时长 |

## 5. 窗口层设计（Lead）

- 单个 `NSPanel`：`styleMask = [.borderless, .nonactivatingPanel]`，`isFloatingPanel = true`，
  `level = .mainMenu + 1`（25，即 status 级，仍低于 popUpMenu/screensaver），
  `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`，
  透明背景、`hasShadow = false`、`canBecomeKey = false`。
- 收起窗口在刘海两侧各保留至少 26 pt 的余量，指示条更宽时随其扩展。悬浮展开只认刘海和已启用的指示条，不认两侧透明余量。
- 展开窗口是「居中面板 ∪ 收起窗口」，保证鼠标从刘海到面板的路径连续。面板宽 400 pt，主体位于菜单栏下方。
- 每 0.1 秒检查一次鼠标位置。相对起点移动超过 6 pt、离开热区、按住鼠标都会重置停留判定；停稳约 0.3 秒后展开，移开 0.35 秒后收起。点击直接展开并固定。
- 无刘海屏幕（外接显示器）：回退为菜单栏下方居中的常驻小胶囊，交互一致。
- 屏幕参数变化（`NSApplication.didChangeScreenParametersNotification`）重新计算几何。

## 6. 验收标准与实测结果

| # | 标准 | 结果 |
| --- | --- | --- |
| 1 | `swift build` / `swift test` 通过 | ✅ 64 tests in 8 suites passed（`scripts/test.sh`） |
| 2 | 探针输出真实值 | ✅ `cores=15 gpu 62-73% mem 15.4G/24.0G net en0 disk 42.1% cpuTemp 63°C fans 4092/4425rpm` |
| 3 | 常驻 CPU < 1 %、内存 < 60 MB | ✅ 收起态 **0.08 % / 14.2 MB 物理占用**（RSS 53.5 MB） |
| 4 | 窗口几何与刘海对齐、展开包含收起 | ✅ `--selftest` 52/52 通过 |
| 5 | 悬浮展开 / 移开收起 / 不遮菜单栏 | ✅ 端到端光标测试 PASS；收起态离屏位图最大 alpha = 0 |
| 6 | 常驻指示条可配、可关、不破坏常驻开销 | ✅ 自检 62/62 含指示条几何/绘制断言：两侧等长、内容居中、没指标不画、展开不多耳朵 |
| 7 | 设置界面可开、可渲染、可持久化 | ✅ 自检对设置窗口做离屏渲染断言（覆盖率 99.8 %） |
| 8 | 温度/风扇可读且不拖垮开销 | ✅ 三级节流后单次读取 ≤ 8 ms；无人查看时降到 30 拍一次 |

补充实测（6 段 60s `--benchmark`，两次运行取一致值）：收起态 0.07–0.08 %、展开态 0.80–1.02 %、
展开静态重绘地板 0.33 %、完全空闲 0.12–0.18 %。
无泄漏（`scripts/soak.sh` 单进程 20000 拍）：全部传感器 0.8 B/拍。

## 7. 后期修正（与初版设计的差异）

1. **收起态不构建 SwiftUI 视图树**（原设计是 `opacity(0)` 保留视图）。
   实测只要内容存在，SwiftUI 就初始化渲染管线，物理占用 101.5 MB；改为条件构建后降到 10.3 MB。
   代价：首次悬浮时现构建视图树（实测无感）。
2. **弃用 `.ultraThinMaterial`**：灵动岛本体是纯黑，实色更还原，且少一层背景滤镜。
3. **CPU 计量改用 `getrusage`**：`task_info(MACH_TASK_BASIC_INFO)` 的 user_time/system_time
   在本机会长时间不更新，导致"采样 8 次却报告 0 ms"的假数据。
4. **`setEventHandler` 闭包必须标 `@Sendable`**：否则继承 `@MainActor` 隔离，运行时刷 data race 警告。
5. **"240 字节/拍的泄漏"是误判**：`/usr/bin/time -l` 报的是峰值 RSS，
   不同时长对比会得出假结论；正确的做法是同进程内前后差值 + 加大拍数看是否线性
   （已固化为 `scripts/soak.sh`）。
6. **面板里不能用 `Image(systemName:)`**：SF Symbol 在每秒重绘时会被反复渲染，
   展开态 CPU 明显上升；改用文字标签 + `Canvas` 绘制。
7. **每核心占用条改为单个 `Canvas`**：15 组 VStack/Shape/Text（≈45 个视图）→ 1 个 Canvas，
   展开态更新重绘成本显著下降。

## 8. 刘海常驻指示条与设置界面

- **指示条**：刘海左右各可选一个指标（CPU／内存／GPU／网络／磁盘／温度／风扇）。
  做法是 `NotchIndicatorView`（**纯 AppKit 手绘**，不引入 SwiftUI）——因为 SwiftUI 只要渲染就会
  拉起整条渲染管线，常驻物理占用会从 14 MB 涨到 100 MB。
  - 耳长是**统一的单一配置**（`Preferences.earWidth`，默认 88pt），两侧等长、与内容无关，数值居中；
    没选指标那一侧 `earWidth = 0`，`tabRect` 只包含刘海。
  - 填充必须是**纯黑**：物理刘海是纯黑，近黑（RGB 11,11,13）在浅色壁纸下会明显色差，
    看起来像"指示条和灵动岛分离"。
  - `indicatorHeight` 将系统报告的缺口高度转换为整数屏幕像素，默认补一行且不超菜单栏。本机 38 pt → 38.5 pt（2× 下为 76 → 77 px）。`earHeightAdjustment` 持久化相对自动高度的偏移（±4 px，实际可增高度按屏幕裁剪），不受面板缩放影响。只调整物理刘海两侧的绘制和命中区域，不改变圆槽或展开窗口。
    内侧背景直接延伸到刘海遮挡区，不再用估算的圆弧拼接；只给外侧做圆角。文字和伸缩锚点不变。
- **布局不变式**（指示条左右宽度可能不等时尤其重要）：收起 frame 不再以刘海为对称中心，
  因此展开 frame 必须取「居中面板矩形 ∪ 收起 frame」的并集，面板体仍以刘海居中。
  自检里有对应断言（`展开 frame 仍完整包含收起 frame`、`面板体以刘海为水平居中`）。
- **设置界面**：SwiftUI `Form` + 实时刘海示意图；窗口关闭即释放 controller（连带释放 SwiftUI 图）。
  自检通过离屏渲染断言它真的画出了内容（无法用鼠标点的环境下这是唯一可行的验证）。
- **开机自启**：优先 `SMAppService.mainApp`（系统登录项可见可管理），失败退回 `~/Library/LaunchAgents` plist。

## 9. 温度/风扇的性能设计（Apple Silicon）

每次 `IOHIDServiceClientCopyEvent` 是一次 ~0.75 ms 的同步 IPC，全量读 76 个服务 = 78 ms/拍。
三级应对：轮转切片（每拍 8 个，≈7 ms，按同名实例交错排序）→ 隔拍刷新（默认 5 拍）→
自适应降频（无人查看时 30 拍，`MonitorService.thermalIsVisible`）。
另外 HID 的 76 个服务只有 17 个唯一名字，对外按名字去重保留最大值（否则 `ThermalSensor.id == name`
会出现重复 id，SwiftUI `ForEach` 会异常）。

## 10. 历史统计（本地记录）

小时、天两级独立累加，定长记录，追加为主。文件格式未变。

| 数据 | 文件 | 保留 |
| --- | --- | --- |
| 系统小时 | `hours.bin` | 180 天 |
| 系统日汇总 | `days.bin` | 永久 |
| 应用小时 | `app-hours.bin` | 7 天，按完整自然日清理 |
| 应用日汇总 | `app-days.bin` | 40 天 |

- `MonitorService` 以相邻快照的 `awakeTime` 差值积分，忽略启动、唤醒的基线，不再把悬浮补采算成一次完整刷新周期。
- `HistoryReport` 在打开历史窗口、切换范围或刷新时才查询。日历按需加载，悬停仅预览；点入某小时才查询 `[整点, 下一整点)` 的应用。没有新增常驻采样或计时器。
- 每小时 CPU 平均占用 = 核心秒 ÷ 记录秒数 ÷ 逻辑核心数。周、月按天汇总；无采样与 0 占用分开，夏令时按实际 23/25 小时分桶。与前一天、前七天或上月比较时只取两边有记录的已结束对应小时，缺失的月末日期不参与。
- 应用按进程名汇总。小时明细过期时只提供日级排行，不给用户伪造某小时的数值。旧版已覆盖且已丢失小时明细的应用日数据无法恢复。

按应用归属的两条数据来源（都实测过）：

- **CPU / 内存**：`proc_listallpids` + `proc_pid_rusage(RUSAGE_INFO_CURRENT)`，196 个进程 **0.49 ms**；
  `ri_user_time`/`ri_system_time` 是纳秒，`ri_phys_footprint` 是字节；用 `proc_name` 取名字。
- **网络**：调用 `/usr/bin/nettop -P -x -l 1 -J bytes_in,bytes_out -n`（**单次 10 ms**），
  它给的是**进程启动以来的累计值** → 按 `(pid, 名字)` 缓存上次值做差分；PID 会复用，
  名字变了必须重置基线（所以启动后的第一拍只建立基线、没有应用流量数据）。

写入路径全部是"内存聚合 + 后台队列落盘"：`record(snapshot:)` 实测 **0.0008 ms**，
`record(appSamples:)` 0.006 ms，采集器 2.38 ms/5s。开启后常驻开销 0.07% → **约 0.15% CPU / 16 MB**。

> 踩坑：压缩/清理会为所有文件调度 `rewriteAll`，而名字表的 `rewritePayloadLocked` 返回空 Data
> （它设计上只追加）→ 第一次清理就把名字表清空，重启后应用 `path` 全丢。
> 从 1.2.0 起不再写名字路径旁表，应用名随定长记录保存。

## 11. 适配不同核心数的 Mac

**面板宽度固定（`Theme.panelWidth` = 400pt），核心数只改变每根柱子的宽度。**

列宽 = `(内容宽度 − 间距 × (核数 − 1)) / 核数`，几何部分抽成纯函数 `CoreGridLayout`：

| 核心数 | 6 | 8 | 10 | 12 | 15 | 18 | 24 | 32 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 柱宽 | 58.8pt | 43.4pt | 34.1pt | 27.9pt | **21.7pt** | 17.6pt | 13.4pt | 9.6pt |

每种核心数下柱子总宽都正好填满 368pt 内容宽，不溢出（自检逐项断言）。

两个适配点：

1. **柱下的百分比数字不能无条件画**。font 8 的等宽数字放三位数需要约 15.5pt 列宽；
   24 核只有 13.4pt、32 核 9.6pt，画上去会挤成一团。
   现在列宽 < 15.5pt 时自动隐藏数字，把高度让给柱子（信息反而更清楚）。
2. 核数 ≥ 20 时间距从 3pt 收紧到 2pt，给柱子多留宽度。

核心数取自 `ProcessInfo.processorCount`；刘海与屏幕几何逐机探测（`ScreenGeometry`）；
没有刘海的机型走顶部圆槽模式。代码里没有任何写死的机型/核心数假设。

## 12. 历史统计的两个显示 bug（1.0.3 修复）

1. **"每天负载"的悬浮提示把日期显示成了钟点**：多日视图沿用了单日的 `label + ":00"`，
   于是"10 号"显示成 `10:00`。现在统一走纯函数 `HistoryChartData.tooltipTitle`
   ——单日按钟点（`17:00`）、多日按月日（`10 月 10 日`）。
2. **每天的文字数值取了当天最后一个小时**：柱高用的是当天总和（对），但文字是逐小时覆盖
   而不是累加（错）。现在用 `HistoryChartData.dailyTotals` 按天汇总，文字与柱高同源。

两条都补了纯函数断言（跨小时相加 400 = 100 + 300、不丢小时、流量同样按天汇总）。

日历与多日图共用按天统计逻辑：CPU 核心时间相加后换算为整机平均占用；网络字节求和；内存按小时桶的 `coveredSeconds` 加权。应用内存排行用的是峰值。

乱序补录曾导致汇总翻倍：查询用首个小时桶作为小时明细与天汇总的分界，而此前只合并相邻记录。现在写入和加载时都按时间有序合并，常规顺序写入仍直接追加。单测覆盖补录、同一小时多次封口及重新加载。

## 13. 历史统计的存储优化（1.2.0）

第一版按"能存就存"实现，实测 19 小时占 **294 KB**（跑到 460 KB 时被注意到）。逐项拆解后
发现大部分字节花在**界面从不读取的数据**上：

| 数据 | 测量 | 问题 |
| --- | --- | --- |
| `minutes.bin` | 1126 条 × 72B = 79 KB（101 KB/天） | **界面从不读分钟明细**（只有单测在用），纯粹是写进去没人看 |
| `app-hours.bin` | 932 条 × 128B = 117 KB（150 KB/天） | 过滤规则里有"网络 > 0 字节"，几乎放行所有联网后台进程 → **50 个应用/小时** |
| `app-names.bin` | 70 KB | name→path 只追加、**从不清理**，而界面只显示应用名 |
| `app-days.bin` | 222 条 × 128B | 保留 180 天，但"本月"视图只需要 40 天 |

**四项改动**：

1. **停写分钟明细**：`record(snapshot:)` 不再维护分钟累加器，启动时删除历史遗留的 `minutes.bin`。
   查询层随之调整——原来"最细粒度"是分钟，现在改成 **未封口的当前小时 + 已封口的小时桶**。
   同时给 `LiveAccumulator` 加了 `firstSampleAt/lastSampleAt`：未封口桶的 `start` 是整点，
   直接拿它判重叠的话，"9:15 才开始采"的这一小时会被算成 9:00–9:01，落在查询窗口之外。
2. **应用阈值收紧**：CPU 0.02 → **0.1 秒**，网络 `> 0` → **≥ 64 KB**，内存 128 → **300 MB**。
   实测本机 89 个进程：旧规则留 14 个、新规则留 6 个。
3. **弃用 name→path 旁表**：界面只用得到名字，而每个进程的完整路径
   （`/Applications/X.app/Contents/MacOS/X` ≈ 45 字节）会无界累积。`AppUsage.path` 恒为 nil，
   `app-names.bin` 启动时删除。
4. **app-days 保留期 180 → 40 天**（仍完整覆盖"本月"）。

**顺手改对的一处语义**：小时桶改为**整桶计入**，不再按"与查询窗口的重叠比例"折算。
折算的前提是"更细的分钟明细会补上边界"，分钟停写后它只会失真
（"只在 11:00:00 采过两拍"的小时被按 50% 计）。代价是跨天窗口开头最多差 1 小时；
"今天"视图不受影响（窗口边界正好在整点）。

**效果**：重启后本地存储 **460 KB → 200 KB**；按新规则外推稳态从约 **6.2 MB → 200–350 KB**。
没有做记录量化（128B → 48B）：阈值收紧后它的边际收益只剩约 0.6 MB，却要动二进制格式、
清空现有历史，不划算。

## 14. 网络信息（IP / 网关 / 连接方式）

监控正文仍高 273 pt，底部两行依次显示「连接方式 / IP / 网关 · 开机时长」和「温度 / 风扇 · 磁盘」。开机时长保留悬停启动日期。

- **IPv4 地址**：`getifaddrs` 枚举里取主接口的 `AF_INET` 项。
  坑：手算 `sockaddr_in.sin_addr` 偏移很容易错（Darwin 上是
  `sin_len(1) + sin_family(1) + sin_port(2)` = 4 字节，我按 5 算过一次，读出 `0.0.0.1`）。
  用 `UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self)` 类型化绑定即可。
- **默认网关**：`SCDynamicStore` 的 `State:/Network/Global/IPv4` → `Router`，
  和 `PrimaryInterface` 同一次查询拿到，跟随原有的 2 秒 TTL 缓存。
- **连接方式**：**不能按接口名猜**（Apple Silicon 上 en0 通常是 Wi-Fi，但接雷雳网卡/以太网时
  主接口可能是 en5、en7）。用 `SCNetworkInterfaceCopyAll()` 按 BSD 名匹配，
  读 `SCNetworkInterfaceGetInterfaceType()` → IEEE80211=Wi-Fi、Ethernet=以太网、
  WWAN=蜂窝、PPP/IPSec=VPN、Bridge/Bond/VLAN=对应类型。
  界面显示的是本地化后的"Wi-Fi / 以太网"，而不是 en0 这种标识。


## 15. 异常事件

`HistoryStore` 在原有锁内驱动 `LoadEventDetector`，读取同一份 `SystemSnapshot` 和进程增量，不并行启动第二套监控。普通时段仅在内存中暂存最近 10 秒的简化采样点；不写逐秒日志。

| 指标 | 进入 | 退出 |
| --- | --- | --- |
| CPU 占整机 | ≥ 85% | < 75% |
| GPU | ≥ 90% | < 80% |
| 已用内存 / 物理内存 | ≥ 90% | < 87% |
| 上下行合计 | ≥ 20 MiB/s | < 10 MiB/s |
| 系统热压力 | serious / critical | fair / nominal |

- 每项独立计时，首次观测越线后持续 5 秒确认。多个持续指标并为一条，全部回落 8 秒才结束；持续时间不含恢复尾段。基线、休眠、退出、时间回拨和超过 15 秒的采样断档会中断记录，不把断档当作高负载。
- 从首次观测到越线起，复用 `MonitorService` 的定时器，最长 45 秒把采样间隔缩短至不超过 1 秒。原来更快的间隔保留。网络越线时也会利用已有的应用采样节拍（默认 5 秒）提前刷新 `nettop`。恢复后回到常规频率。低频采样无法发现完全落在两拍之间的尖峰。
- 曲线最多保留 80 个点，超长事件抽稀，精确峰值单独记录。进程只保留 CPU 平均核数、峰值内存、双向速率各自的最高观察值和进程名。CPU 和网络使用各自成功采样的基线，不把事件前的增量计入事件。没有 GPU 进程归属，也不记录路径、IP 或命令行。
- `LoadEventJournal` 以 UUID 命名 `History/*.lsevent`，在既有串行队列原子写入二进制 plist。确认时、每分钟、结束和显式 flush 时写检查点。重启看到未正常结束的事件标记为中断。最多 64 条、30 天，启动、跨天和写入时清理；清空会等待在途写入，随后删除事件及原有统计。原有 `.bin` 不迁移。
- 历史页按事件与范围的交集查询，跨小时的事件可在两边找到。打开历史窗口时才由采样回调通知界面更新事件，无额外常驻计时器。


## 16. 刘海工具与权限边界

- `AppDelegate` 给各屏幕注入同一个 `Workspace`。收起态只用 AppKit 画数量；展开才挂载 36 pt 工具栏和当前页。普通点击固定只作用于监控内容，工具页的点击和拖动交给控件，仅剪贴板页面允许搜索框拿键盘焦点。
- `FileApproach` 结合外部拖动鼠标事件与 100 ms 轮询，按下期间才启用 25 ms 跟踪。触控板按键状态短暂波动时保留 150 ms 宽限。只在接近区检查 drag pasteboard 类型，延迟发布可重试；拒绝旧板与自身拖出。AppKit `draggingEntered`、`draggingUpdated` 和松手前共用接收判定。拖出向外部应用声明 copy / generic，不请求移动，按 `NSDraggingSource` 完成回调和发起时的 ID 集合清理，取消、自拖与无法解析的引用都不清理。
- `ShelfCache` 在拖入时判断来源。应用容器、群组容器和临时目录的普通文件先 `clonefile`，不支持时复制，落在用户临时目录 `.litestats/<工作区散列>/<记录 UUID>/原名`。初始书签仍保留；若系统回收临时目录可回退原文件，旧索引仍可加载。自动收集的系统截图、普通本地文件和目录只保留书签。批量暂存失败回滚新副本，取消拖出保留，手动移除清理，成功拖出延迟一小时清理以供接收方异步读取；重启回收过期孤立目录。`DragExport` 单文件优先使用已有副本。批量起拖时按实时 ID 集合解析，优先在一个临时目录内快速克隆并处理重名；无克隆能力时保留原引用。会话开始时回读系统拖放板，清单不符则不清空。该检查不代表第三方应用逐项确认接收。
- 打包拖出：按下开始后台准备隔离目录，用系统 `bsdtar` 输出 UTF-8 ZIP，不把源路径当作参数。仅压缩完成且仍在拖动时发起单 URL 会话，提前松手取消。临时产物沿用拖出延迟清理策略。
- `MediaThumbnails` 在独立 actor 中用 ImageIO 和 AVFoundation 为可见条目生成最长边 108 px 的缩略图；视频只取首帧，不持有播放器。NSCache 预算为 72 张、4 MiB，按文件路径、大小与修改时间区分。
- `WorkspaceStore` 在 `Application Support/LiteStats/Workspace` 保存 `shelf.plist`、`clips.plist` 和 UUID 命名的正文。目录模式 0700，文件保留 URL 书签及可选临时路径，去重按路径，书签解析不主动挂载磁盘。移除只更新索引，绝不操作原文件。剪贴板正文未额外加密；索引含文本预览。图片按需生成缩略图，不将全尺寸图片放入常驻模型。
- 剪贴板默认关闭。启用或恢复时仅建立 changeCount 基线，此后每 0.6 秒检查，暂停撤销计时器。跳过显式敏感和临时标记、自己的复制回写；平台禁止访问时停止。普通记录最近 100 条，收藏单独保留。单张图片 24 MiB、文本 1 MiB、单组 256 个文件，缓存载荷预算 128 MiB；超限先淘汰普通记录。历史统计的清空和剪贴板的清空互相独立。
- 复用历史图片时先检查原始数据，再清空粘贴板。`ClipboardImage` 在一个 `NSPasteboardItem` 中发布 PNG 与 TIFF：TIFF 原图补充 PNG，PNG 原图按需提供 TIFF；复制和拖出共用，不持久化第二份图片。确认写入时的 `changeCount` 和 PNG 回读内容后才提示成功。面板 `becomesKeyOnlyIfNeeded`，搜索后复制会归还键盘焦点。`--selftest` 用独立粘贴板和富文本框验证「图片 → 文本 → 点回图片 → 粘贴附件」，含暂停、重载、损坏与防重复采集。
- Finder 的单张图片走 `.files`，仍只持久化原文件书签。点击时按需补充 PNG/TIFF（24 MiB、4000 万像素以内），同一项保留原 URL；⌥ 点击只提供图像。拖出、多选和不支持的文件保留原文件语义。测试用独立粘贴板重放「文件 URL → 文本 → 回选旧文件」。
- `ScreenshotMonitor` 在暂存与自动加入开关均打开时监听系统截图目录，按 `location-screenshot`、`location`、桌面顺序解析，应用启动和打开设置时刷新。FSEvents 仅处理目录直属的新图片，按创建时间、文件类型和系统截图扩展属性识别，忽略隐藏文件、旧截图与普通图片。按文件编号和创建时间抑制重复事件，沿用暂存书签。无桌面扫描、全局按键监听、截屏操作或剪贴板写入。自检在临时目录内生成带截图标记的图片，覆盖改名、重复事件、暂停与重启。
- 入口优先级为显式页签、文件拖入、非空且已启用的暂存区、监控。仅真正展开时重新选择，不打断用户当前页面。清空暂存无需确认，剪贴板的清空确认保留。

- `panelScale` 以 100% 为基准，75%–150% 间每 5% 一档，按目标屏幕可用空间限制实际比例。窗口、裁剪轮廓、正文、工具栏点击边界与拖入区域共用比例；菜单栏带和收起态几何不变。仅触发布局更新，不重置采样定时器。外接屏上允许目标面板比收起圆槽更窄。
- 监控、文件暂存、剪贴板和风扇控制四个页签仅显示图标，提供悬停和辅助功能名称。剪贴板以 `tools.recordClipboard` 是否已设置区分首次使用和暂停。暂停后不再在悬浮窗重复引导。

## 17. 风扇控制：按需服务与回滚

- 主程序保存调速计划，不在启动时重应用。UI 只显示散热增强和固定散热；系统控制作为恢复操作，协议保留自动模式。`FanRequest` 接受 0（不限时）、300、600、1800 秒；不限时只取消截止时间，不取消心跳与热保护。各屏共用 `Workspace` 中按需创建的 `FanSession`，切页或收起仍继续；退出、睡眠、手动恢复、断连或到期时结束。切换模式或重新定时须先收到旧策略释放成功的答复。不限时、同模式调节通过现有心跳通道传递单字节档位；仅在首个有效心跳后接受，按原模式和硬件区间校验，独立应答。写入前重新校验温度、模式和旧目标，不释放再接管。
- 单独熄屏只暂停统计。整机睡眠时释放风扇，`FanWakePolicy` 在内存中保存已确认的不限时请求；唤醒和旧会话确认正常释放都到达后才能取出一次。重新校验已有服务、读取硬件并通过原热保护路径，不重新弹窗授权。手动停止、退出、故障和定时请求不会重新接管。
- 完整构建把已签名辅助文件的 SHA-256 固化在主程序中。首次「安装并应用」通过系统管理员授权安装 `/Library/PrivilegedHelperTools/dev.litestats.fans` 与 `/Library/LaunchDaemons/dev.litestats.fans.plist`，不保存密码。XPC 请求按需启动，空闲约 20–30 秒后退出。未使用时无常驻采样。卸载入口在风扇面板「…」，先退出手动控制。
- 双向 XPC 签名要求绑定具体 CDHash，服务还核对安装用户 UID。临时签名构建更新或切换用户需要重新授权。XPC 仅接受受限的风扇计划和匿名 socket 文件描述符，后者用于心跳和状态回传；无任意文件、命令或 SMC 键接口。服务端互斥，一次执行一份计划。
- `FanLayout` 精确匹配 32 个 M1–M6 MacBook Pro 机型标识（6 个单扇、26 个双扇）。模式键须整组唯一且一致（`Fimd` 或 `FiMd`，i 为风扇编号），读写同键；温度识别 `PMU tdie`、`pACC MTR Temp`、`eACC MTR Temp`。不同机型的实际写入、回滚需单独验证。布局由本机 `hw.model` 决定，不能由客户端指定，不能因双扇漏读而降级为单扇。`FanHardwareReader` 在安装授权前进行只读检查，辅助进程独立复核 `FNum`、模式、键类型、转速范围和传感器；任一不匹配不接管。接管前和手动控制期间每拍以全量 HID 新读数为准；所有风扇均处于自动且实测停转时只探测 SMC，不轮询全量温度。传感器失效、写入失败或转速持续不符时，两种模式都归还控制并停止。
- `FanPlan.demand` 区分两种模式。增强在最高芯片温度 ≥ 90°C 时取常规加成与每只风扇上限的 90%（向上取整）中较大值；≥ 95°C 或 `serious` 请求该扇上限。以上为应用策略。`FanGovernor` 每拍检查，立即升档，连续 5 秒低于当前档才降档。跨档不重置连续写入偏差和同向电机停滞的计时。手动控制中始终使用接管时的基准，不重复加成。
- `critical` 或未知热压力下，增强先归还并确认自动模式，清空旧基准；通过 `cooling`/`updatedCooling` 报告系统接管，仍遵守心跳和原定截止时间。连续 5 秒解除后按最新系统目标和当时的温度档重新接管。固定模式 ≥ 90°C 或严重及以上热压力时停止；≥ 80°C 时也不允许压低接管前的系统目标。固定保护和硬件故障均不自动恢复。
- 风扇页挂载期间用 `FanTelemetry` 在后台每 0.5 秒只读风扇寄存器；计划应答时立即读回，正在确认或调速时每 0.2 秒刷新，收起或切页取消。`DispatchSourceRead` 处理就绪和控制应答，1 秒计时器负责心跳与超时；刚退出手动控制再切增强时先等一拍，减少误用旧目标的风险。
- 增强逐只判断：实测或系统目标为 0 则留在自动模式，全部停转时回复 `waiting`。起转后按 `系统目标 × (1 + 增幅 / 100)` 四舍五入并限制到硬件范围。手动模式读回的是写入目标，只用于校验，不代表实时系统需求。固定模式取所有风扇区间交集内的整百 RPM，可主动起转。
- 读回校验区分模式丢失、连续三次目标偏差超过 80 RPM 和电机响应。实测偏差超过 `max(500 RPM, 20%)` 持续 8 秒时，只有初次调速、目标已确认、最近 3 秒内误差又缩小至少 100 RPM 才继续等待，最长 15 秒。误差用单调时钟计时，重复采样不会提前触发。系统日志 `dev.litestats.app / FanControl` 记录控制应答耗时、每扇写入、首次接近目标和校验失败时的读数，不持续写采样日志。
- 写模式前登记回滚责任。按已确认的布局逐只恢复并读回，恢复未确认时界面告警。辅助进程被强杀、硬件拒绝写入或无法响应时不保证恢复。`FanControlTests` 使用假驱动和匿名 XPC 验证，`--probe` 只读，`--selftest` 只检查界面与打包摘要。真机安装、写入和恢复未验收。


## 18. 设置与历史窗口

`WindowShell` 统一左右分栏、背景、导航和暗浅外观，窗口可缩放。设置只挂载当前分类，进程开销只在「关于」页采样；历史左侧分别选择时间范围和明细类型，切换排行与事件时保留现有日期、指标和小时选择。统计加载仍使用原有 `HistoryReport` 和本地存储，不重算或迁移旧记录。
