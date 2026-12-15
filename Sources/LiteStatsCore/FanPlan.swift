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

    public func target(for fan: FanReading, temperature: Double?, pressure: ProcessInfo.ThermalState) -> Double? {
        guard let low = fan.minRPM, let high = fan.maxRPM, low.isFinite, high.isFinite,
              low > 0, high > low, high <= 30_000, let temperature, (0...125).contains(temperature),
              pressure == .nominal || pressure == .fair, temperature < 90 else { return nil }
        let rpm: Double
        switch mode {
        case .automatic: return nil
        case .boost:
            guard let actual = fan.rpm, actual.isFinite, actual > 0,
                  let target = fan.targetRPM, target > 0, target <= high, (1...100).contains(boost) else { return nil }
            rpm = target * (1 + boost / 100)
        case .fixed:
            guard fixedRPM.isFinite else { return nil }
            rpm = fixedRPM
        }
        return min(high, max(low, rpm.rounded()))
    }
}
