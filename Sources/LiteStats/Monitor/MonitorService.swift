import AppKit
import Foundation
import LiteStatsCore

/// 定长环形缓冲，用于迷你折线图（避免 `removeFirst` 之外的任何分配）。
struct RingBuffer {
    private(set) var values: [Double] = []
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        values.reserveCapacity(self.capacity)
    }

    mutating func append(_ value: Double) {
        if values.count == capacity {
            values.removeFirst()
        }
        values.append(value)
    }

    mutating func removeAll() {
        values.removeAll(keepingCapacity: true)
    }
}

/// 采样调度与历史缓存。UI 只读这里的数据。
///
/// 开销控制：
/// - 单个 `DispatchSourceTimer`，跑在 utility 队列上；采样本身是"被调用一次算一次"，不含定时器；
/// - 收起态降频（默认 2 s），展开态升频（默认 1 s），悬浮瞬间立刻补一拍；
/// - 系统/屏幕休眠时完全停止采样。
@MainActor
@Observable
final class MonitorService {
    private(set) var snapshot: SystemSnapshot?
    private(set) var sampleCount = 0
    private(set) var lastSampleMillis: Double = 0

    private(set) var cpuHistory = RingBuffer(capacity: 60)
    private(set) var memoryHistory = RingBuffer(capacity: 60)
    private(set) var gpuHistory = RingBuffer(capacity: 60)
    private(set) var downHistory = RingBuffer(capacity: 60)
    private(set) var upHistory = RingBuffer(capacity: 60)

    /// 面板是否展开：决定采样频率
    var isPanelExpanded = false {
        didSet {
            guard oldValue != isPanelExpanded else { return }
            if isPanelExpanded { sampleNow() }
            restartTimer()
        }
    }

    /// 每拍数据到达时回调。常驻指示条走这条路（纯 AppKit 绘制，不经过 SwiftUI）。
    var onSnapshot: ((SystemSnapshot, TimeInterval) -> Void)?
    private var previousAwakeTime: TimeInterval?

    private let monitor: SystemMonitor
    private let queue = DispatchQueue(label: "com.litestats.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var started = false

    /// 采样间隔：收起态可以慢一点（省电），展开态快一点（跟手）
    var intervalExpanded: TimeInterval = 1.0
    var intervalCollapsed: TimeInterval = 2.0

    init(configuration: MonitorConfiguration = .init()) {
        self.monitor = SystemMonitor(configuration: configuration)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(systemWillSleep(_:)),
                       name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemDidWake(_:)),
                       name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemWillSleep(_:)),
                       name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemDidWake(_:)),
                       name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    var coreCount: Int { monitor.coreCount }
    var onSuspend: (() -> Void)?
    var onSystemSleep: (() -> Void)?
    var onSystemWake: (() -> Void)?
    private var capturingEvent = false
    var interval: TimeInterval {
        let normal = isPanelExpanded ? intervalExpanded : intervalCollapsed
        return capturingEvent ? min(1, normal) : normal
    }

    /// 复用原定时器；用户已选 0.5s/1s 时不重建、不降速。
    func setEventCapture(_ enabled: Bool) {
        let before = interval
        capturingEvent = enabled
        if interval != before { restartTimer() }
    }

    /// 是否有人在看温度/风扇（面板展开，或指示条选了温度/风扇）。
    ///
    /// 为什么需要这个开关：Apple Silicon 上读一个温度传感器要 ~0.75ms 的同步 IPC，
    /// 即使只读 8 个切片也要 ~10ms。没人看的时候没必要每 5 拍就花这笔钱，
    /// 所以这里把刷新周期从 5 拍放宽到 30 拍（10ms/30s ≈ 0.03% CPU）。
    var thermalIsVisible = false {
        didSet {
            guard oldValue != thermalIsVisible else { return }
            applyThermalCadence()
        }
    }

    private func applyThermalCadence() {
        var config = monitor.configuration
        config.thermalRefreshEveryNTicks = thermalIsVisible ? 5 : 30
        monitor.configuration = config
    }

    func setIntervals(expanded: TimeInterval, collapsed: TimeInterval) {
        intervalExpanded = max(0.2, expanded)
        intervalCollapsed = max(0.2, collapsed)
        restartTimer()
    }

    func start() {
        guard !started else { return }
        started = true
        // 先同步跑一拍建立基线，避免首次展开时增量指标全是 0
        sampleNow()
        restartTimer()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        started = false
        previousAwakeTime = nil
        capturingEvent = false
        onSuspend?()
    }

    private func restartTimer() {
        guard started else { return }
        timer?.cancel()
        // 注意 1：必须在闭包外取出 monitor（SystemMonitor 是 Sendable 的值持有者）。
        // 注意 2：闭包必须显式标 `@Sendable`。`setEventHandler` 的参数类型没有 @Sendable，
        //         于是这个闭包会**继承**外层的 @MainActor 隔离，被 DispatchSource 在后台队列
        //         调用时 Swift 运行时会判定"@MainActor 函数不在主线程执行"并反复报 data race。
        let monitor = self.monitor
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(120))
        t.setEventHandler { @Sendable [weak self] in
            let t0 = DispatchTime.now()
            let snap = monitor.sample()
            let millis = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
            Task { @MainActor in self?.ingest(snap, sampleMillis: millis) }
        }
        t.resume()
        timer = t
    }

    /// 立刻补一拍（悬浮展开时调用，保证数据是新的）
    func sampleNow() {
        let monitor = self.monitor
        queue.async { [weak self] in
            let t0 = DispatchTime.now()
            let snap = monitor.sample()
            let millis = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
            Task { @MainActor in self?.ingest(snap, sampleMillis: millis) }
        }
    }

    private func ingest(_ snap: SystemSnapshot, sampleMillis: Double) {
        snapshot = snap
        sampleCount += 1
        lastSampleMillis = sampleMillis
        cpuHistory.append(snap.cpu.total)
        memoryHistory.append(snap.memory.usage)
        gpuHistory.append(snap.gpu.utilization ?? 0)
        downHistory.append(snap.network.download)
        upHistory.append(snap.network.upload)
        // 只按清醒时间差积分，不能把睡眠或校时跳变算作负载。启动和唤醒首拍只建立基线。
        let elapsed = previousAwakeTime.map { snap.awakeTime - $0 } ?? 0
        if started { previousAwakeTime = snap.awakeTime }
        onSnapshot?(snap, elapsed)
    }

    @objc private func systemWillSleep(_ note: Notification) {
        // 熄屏仅暂停统计。即使熄屏已先发生，整机睡眠仍须释放风扇。
        if note.name == NSWorkspace.willSleepNotification { onSystemSleep?() }
        if started { stop() }
    }

    @objc private func systemDidWake(_ note: Notification) {
        if note.name == NSWorkspace.didWakeNotification { onSystemWake?() }
        start()
    }
}
