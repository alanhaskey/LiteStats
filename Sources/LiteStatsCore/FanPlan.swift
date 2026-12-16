import Foundation

/// 规划器不持有控制权限。手动目标和固件当前目标必须分别展示，不能把预测当作写入成功。
public struct FanPlan: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case automatic, boost, fixed }
    public var mode: Mode = .automatic
    public var fixedRPM = 3500.0
    public var boost = 25.0
    public init() {}

    public static let fixedStep = 100.0
    public static func fixedRange(for fans: [FanReading]) -> ClosedRange<Double>? {
        let lows = fans.compactMap(\.minRPM), highs = fans.compactMap(\.maxRPM)
        guard lows.count == fans.count, highs.count == fans.count,
              let low = lows.max(), let high = highs.min(), low > 0, high <= 30_000 else { return nil }
        let first = ceil(low / fixedStep) * fixedStep, last = floor(high / fixedStep) * fixedStep
        return first < last ? first...last : nil
    }

    public static func snappedRPM(_ rpm: Double, in range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, (rpm / fixedStep).rounded() * fixedStep))
    }

    // 按每只风扇自己的上限设下限，不用负载猜转速，也不拿手动写入的目标重复加成。
    enum ThermalDemand: Int, Comparable {
        case normal, high, maximum, system
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    func demand(temperature: Double, pressure: ProcessInfo.ThermalState) -> ThermalDemand {
        switch pressure {
        case .nominal, .fair: break
        case .serious: return mode == .boost ? .maximum : .system
        case .critical: return .system
        @unknown default: return .system
        }
        if mode == .automatic { return .system }
        if temperature < 90 { return .normal }
        if mode == .fixed { return .system }
        return temperature >= 95 ? .maximum : .high
    }

    public func target(for fan: FanReading, temperature: Double?, pressure: ProcessInfo.ThermalState) -> Double? {
        guard let temperature, (10...125).contains(temperature) else { return nil }
        return target(for: fan, demand: demand(temperature: temperature, pressure: pressure))
    }

    func target(for fan: FanReading, demand: ThermalDemand) -> Double? {
        guard demand != .system, let low = fan.minRPM, let high = fan.maxRPM, low.isFinite, high.isFinite,
              low > 0, high > low, high <= 30_000 else { return nil }
        let rpm: Double
        switch mode {
        case .automatic: return nil
        case .boost:
            guard let actual = fan.rpm, actual.isFinite, actual > 0,
                  let target = fan.targetRPM, target > 0, target <= high, (1...100).contains(boost) else { return nil }
            let boosted = target * (1 + boost / 100)
            switch demand {
            case .normal: rpm = boosted
            case .high: rpm = max(boosted, ceil(high * 0.9))
            case .maximum: rpm = high
            case .system: return nil
            }
        case .fixed:
            guard fixedRPM.isFinite else { return nil }
            rpm = fixedRPM
        }
        return min(high, max(low, rpm.rounded()))
    }
}

/// 只在进程内保存已生效的不限时策略。唤醒、旧会话成功释放两个条件都到达才发放一次。
package struct FanWakePolicy {
    package private(set) var sleeping = false
    private var pending: FanRequest?
    private var released = false
    package init() {}

    package mutating func suspend(active: FanRequest?) {
        guard !sleeping else { return }
        sleeping = true
        if let active, active.seconds == 0, active.plan.mode != .automatic, active.valid {
            pending = active
            released = false
        }
    }

    package mutating func wake() { sleeping = false }
    package mutating func didRelease(success: Bool) {
        if !success { pending = nil }
        released = success
    }
    package mutating func take() -> FanRequest? {
        guard !sleeping, released else { return nil }
        defer { pending = nil }
        return pending
    }
}
