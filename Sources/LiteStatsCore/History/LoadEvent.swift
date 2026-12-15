import Foundation

/// 记录的是持续的高负载，不推断故障或认定某个应用是原因。
public struct LoadEvent: Codable, Sendable, Identifiable {
    public enum Signal: String, CaseIterable, Codable, Sendable {
        case cpu, gpu, memory, network, thermal

        /// 进入与退出使用不同阈值，避免一次任务在临界值附近被拆成很多事件。
        public var threshold: Double {
            switch self {
            case .cpu: 0.85
            case .gpu, .memory: 0.90
            case .network: 20 * 1_048_576
            case .thermal: 1
            }
        }
        var recovery: Double {
            switch self {
            case .cpu: 0.75
            case .gpu: 0.80
            case .memory: 0.87
            case .network: 10 * 1_048_576
            case .thermal: 1
            }
        }
    }
    public enum Status: String, Codable, Sendable { case recording, recovered, interrupted }

    /// 不保存 IP、路径、进程参数或全量系统快照。热压力来自系统，非缓存温度计。
    public struct Point: Codable, Sendable {
        public let time: Date
        public let cpu: Double
        public let gpu: Double?
        public let memory: Double
        public let traffic: Double
        public let hot: Bool

        init(_ snapshot: SystemSnapshot) {
            func ratio(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }
            time = snapshot.timestamp
            cpu = ratio(snapshot.cpu.total)
            gpu = snapshot.gpu.utilization.flatMap { $0.isFinite ? ratio($0) : nil }
            memory = ratio(snapshot.memory.usage)
            let rate = snapshot.network.download + snapshot.network.upload
            traffic = rate.isFinite ? max(0, rate) : 0
            hot = snapshot.thermalState == .serious || snapshot.thermalState == .critical
        }

        public func value(_ signal: Signal) -> Double? {
            switch signal {
            case .cpu: cpu
            case .gpu: gpu
            case .memory: memory
            case .network: traffic
            case .thermal: hot ? 1 : 0
            }
        }
    }

    public struct Leader: Codable, Sendable {
        public let name: String
        public let value: Double
        public let time: Date
    }

    public let id: UUID
    public let start: Date
    public internal(set) var end: Date
    public internal(set) var status: Status = .recording
    public internal(set) var signals: [Signal]
    public internal(set) var points: [Point]
    public internal(set) var peaks: [Signal: Point] = [:]
    public internal(set) var leaders: [Signal: Leader] = [:]

    public func overlaps(_ interval: DateInterval) -> Bool {
        start < interval.end && end > interval.start
    }
}

/// 串行访问由 HistoryStore 的锁保证。平时仅保留最近 10 秒的数值；越线后才追踪应用。
struct LoadEventDetector {
    typealias Signal = LoadEvent.Signal
    typealias Point = LoadEvent.Point
    private var recent: [Point] = []
    private var highSince: [Signal: Date] = [:]
    private var recoveryStart: Date?
    private var lastCheckpoint: Date?
    private var spacing: TimeInterval = 0.9
    private var appFrames: [AppFrame] = []
    private(set) var active: LoadEvent?

    var wantsFastSamples: Bool {
        guard let now = recent.last?.time, let start = active?.start ?? highSince.values.min() else { return false }
        return now.timeIntervalSince(start) < 45
    }
    var wantsNetwork: Bool { wantsFastSamples && highSince[.network] != nil }

    /// 返回需要写入的单条快照：首次确认、长事件的分钟检查点或结束。不会每拍写盘。
    mutating func record(_ snapshot: SystemSnapshot, interval: Double) -> LoadEvent? {
        let now = snapshot.timestamp
        let gap = recent.last.map { now.timeIntervalSince($0.time) } ?? interval
        guard snapshot.sampleIndex > 0, interval > 0, interval <= 15, gap > 0, gap <= 15 else {
            return interrupt()
        }
        let point = Point(snapshot)
        recent.removeAll { now.timeIntervalSince($0.time) > 10 }
        if recent.count >= 64 { recent.removeFirst() }
        recent.append(point)

        for signal in Signal.allCases {
            if let value = point.value(signal), value >= signal.threshold {
                if highSince[signal] == nil { highSince[signal] = now }
            } else if highSince[signal] != nil {
                highSince.removeValue(forKey: signal)
            }
        }
        if active == nil && highSince.isEmpty {
            appFrames.removeAll(keepingCapacity: true)
            return nil
        }
        let confirmed = Signal.allCases.filter { signal in
            guard let since = highSince[signal] else { return false }
            return now.timeIntervalSince(since) >= 5
        }
        if active == nil {
            guard let start = confirmed.compactMap({ highSince[$0] }).min() else { return nil }
            active = LoadEvent(id: UUID(), start: start, end: now, signals: confirmed, points: [])
            for sample in recent { append(sample, includePeak: sample.time >= start) }
            for frame in appFrames { attach(frame) }
            appFrames.removeAll(keepingCapacity: true)
            lastCheckpoint = now
            return active
        }
        for signal in confirmed where active?.signals.contains(signal) == false {
            active?.signals.append(signal)
        }
        let elevated = active?.signals.contains { (point.value($0) ?? 0) >= $0.recovery } == true
        if elevated { recoveryStart = nil }
        else if recoveryStart == nil { recoveryStart = now }
        active?.end = recoveryStart ?? now
        append(point, includePeak: elevated)
        if let start = recoveryStart, now.timeIntervalSince(start) >= 8 {
            active?.status = .recovered
            // 恢复尾段可能已有另一个指标刚越线，保留它的起点和前置曲线。
            let finished = active
            active = nil
            recoveryStart = nil
            lastCheckpoint = nil
            spacing = 0.9
            return finished
        }
        if now.timeIntervalSince(lastCheckpoint ?? now) >= 60 {
            lastCheckpoint = now
            return active
        }
        return nil
    }

    private mutating func append(_ point: Point, includePeak: Bool) {
        if includePeak {
            for signal in Signal.allCases {
                guard let value = point.value(signal) else { continue }
                if value > (active?.peaks[signal]?.value(signal) ?? -1) { active?.peaks[signal] = point }
            }
        }
        // 无论事件持续多久，恢复期的采样都要保留，不能被长任务的稀疏间隔吞掉。
        let cadence = recoveryStart == nil ? spacing : 0.9
        if let last = active?.points.last, point.time.timeIntervalSince(last.time) < cadence { return }
        active?.points.append(point)
        // 长任务逐级稀疏化；每项精确峰值独立保留，不会随折线抽稀而丢失。
        if let points = active?.points, points.count > 80 {
            active?.points = stride(from: 0, to: points.count, by: 2).map { points[$0] }
            spacing *= 2
        }
    }

    mutating func interrupt() -> LoadEvent? {
        active?.status = .interrupted
        let event = active
        self = Self()
        return event
    }

    private struct AppFrame {
        let time: Date
        let cpuSince: Date?
        let networkSince: Date?
        var leaders: [Signal: LoadEvent.Leader] = [:]
        mutating func consider(_ name: String, _ signal: Signal, _ value: Double) {
            guard value.isFinite, value > (leaders[signal]?.value ?? 0) else { return }
            leaders[signal] = LoadEvent.Leader(name: String(name.prefix(80)), value: value, time: time)
        }
    }

    /// CPU 和网络是差分，只有完整落在事件内的采样窗口才有归属意义。
    mutating func recordApps(_ apps: [AppUsageSample], at time: Date, cpuSince: Date?, networkSince: Date?) {
        guard recoveryStart == nil, active != nil || !highSince.isEmpty else { return }
        var frame = AppFrame(time: time, cpuSince: cpuSince, networkSince: networkSince)
        let cpuSeconds = cpuSince.map { time.timeIntervalSince($0) } ?? 0
        let netSeconds = networkSince.map { time.timeIntervalSince($0) } ?? 0
        for app in apps where !app.name.isEmpty {
            if cpuSeconds > 0 {
                frame.consider(app.name, .cpu, app.cpuSeconds / cpuSeconds)
            }
            frame.consider(app.name, .memory, Double(app.memoryBytes))
            if netSeconds > 0 {
                frame.consider(app.name, .network, (Double(app.networkIn) + Double(app.networkOut)) / netSeconds)
            }
        }
        if active != nil { attach(frame) }
        else {
            if appFrames.count >= 4 { appFrames.removeFirst() }
            appFrames.append(frame)
        }
    }

    private mutating func attach(_ frame: AppFrame) {
        guard let start = active?.start, frame.time >= start else { return }
        for (signal, leader) in frame.leaders {
            if signal == .cpu && (frame.cpuSince ?? .distantPast) < start { continue }
            if signal == .network && (frame.networkSince ?? .distantPast) < start { continue }
            if leader.value > (active?.leaders[signal]?.value ?? 0) { active?.leaders[signal] = leader }
        }
    }
}
