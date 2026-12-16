import Foundation
import Darwin
import OSLog

package enum FanCompatibility {
    // 写入权限按具体机型放行，不能仅凭风扇数推断寄存器可写。
    package static let supported: Bool = {
        var model = [CChar](repeating: 0, count: 128)
        var count = model.count
        guard sysctlbyname("hw.model", &model, &count, nil, 0) == 0 else { return false }
        return String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == "Mac17,9"
    }()
}

/// 每次应用一份只读策略；0 代表不设置截止时间，不代表免除心跳或热保护。
public struct FanRequest: Codable, Sendable, Equatable {
    public static let minutes = [0, 5, 10, 30]
    public let plan: FanPlan
    public let seconds: Int
    public init(plan: FanPlan, seconds: Int = 0) { self.plan = plan; self.seconds = seconds }
    package func deadline(from start: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        seconds == 0 ? nil : start.advanced(by: .seconds(seconds))
    }
    package var valid: Bool {
        Self.minutes.contains { $0 * 60 == seconds } && plan.valid
    }
}

public extension FanPlan {
    var valid: Bool {
        (1...100).contains(boost) && (1...30000).contains(fixedRPM)
            && (mode != .fixed || fixedRPM.truncatingRemainder(dividingBy: Self.fixedStep) == 0)
    }
}

package enum FanFailure: Error, Equatable {
    case invalid, unsupported, occupied, sensor, overheat, write, modeLost, targetRejected, stalled, rampTimeout, restoration
}

package struct FanSample {
    package let fans: [FanReading]
    package let modes: [Int]
    package let hottest: Double?
    package let pressure: ProcessInfo.ThermalState
    package init(fans: [FanReading], modes: [Int], hottest: Double?, pressure: ProcessInfo.ThermalState) {
        self.fans = fans; self.modes = modes; self.hottest = hottest; self.pressure = pressure
    }
}

package protocol FanDriver: AnyObject {
    func bothStoppedInAutomaticMode() throws -> Bool
    func read() throws -> FanSample
    func mode(_ index: Int) throws -> Int
    func setManual(_ manual: Bool, index: Int) throws
    func setRPM(_ rpm: Int, index: Int) throws
}

/// 只在辅助进程中实例化。双风扇视为一个事务，任何一步失败都归还已触碰的风扇。
package final class FanGovernor {
    private let driver: any FanDriver
    private var plan: FanPlan
    private static let log = Logger(subsystem: "dev.litestats.app", category: "FanControl")
    private struct Command {
        let baseline: FanReading
        let rpm: Int
        let issued: ContinuousClock.Instant
        var mismatches = 0
        var bestError: Double
        var lastProgress: ContinuousClock.Instant
        var outsideSince: ContinuousClock.Instant?
        var settled = false
        var reportedArrival = false

        init(baseline: FanReading, desired: Int, actual: Double, now: ContinuousClock.Instant, previous: Command?) {
            self.baseline = baseline
            rpm = desired
            bestError = abs(actual - Double(desired))
            // 温度跨档并不代表电机有进展。连续偏离且仍在同一侧时，保留故障计时。
            if let previous, let since = previous.outsideSince,
               (Double(previous.rpm) - actual) * (Double(desired) - actual) > 0 {
                issued = previous.issued
                lastProgress = previous.lastProgress
                outsideSince = since
            } else {
                issued = now
                lastProgress = now
                outsideSince = now
            }
            mismatches = previous?.mismatches ?? 0
        }

        // 写入确认和电机响应不是同一件事。只有首次升降速、目标已确认且仍在明显逼近时才给额外时间。
        mutating func verify(mode: Int, target: Double, actual: Double, now: ContinuousClock.Instant) throws {
            guard mode == 1 else { throw FanFailure.modeLost }
            let expected = Double(rpm)
            mismatches = abs(target - expected) > 80 ? mismatches + 1 : 0
            guard mismatches < 3 else { throw FanFailure.targetRejected }
            let error = abs(actual - expected)
            if !reportedArrival, mismatches == 0, error <= max(100, expected * 0.05) {
                reportedArrival = true
                let index = baseline.index
                FanGovernor.log.notice("Reached fan=\(index) requested=\(expected) actual=\(actual)")
            }
            if error <= max(500, expected * 0.2) {
                settled = true
                outsideSince = nil
                return
            }
            if outsideSince == nil { outsideSince = now }
            if bestError - error >= 100 {
                bestError = error
                lastProgress = now
            }
            guard let since = outsideSince, now - since >= .seconds(8) else { return }
            guard !settled, mismatches == 0, now - lastProgress < .seconds(3) else { throw FanFailure.stalled }
            guard now - issued < .seconds(15) else { throw FanFailure.rampTimeout }
        }
    }
    private var owned: [Int: Command] = [:]
    package var manual: Bool { !owned.isEmpty }
    package private(set) var cooling = false
    private var appliedDemand = FanPlan.ThermalDemand.normal
    private var lowerSince: ContinuousClock.Instant?

    // 升档立即生效；降档须连续 5 秒落在较低档，避免阈值附近反复写入、重置电机验证。
    private func stabilized(_ next: FanPlan.ThermalDemand, at now: ContinuousClock.Instant) -> FanPlan.ThermalDemand {
        if next < appliedDemand {
            if lowerSince == nil { lowerSince = now }
            guard let lowerSince, now - lowerSince >= .seconds(5) else { return appliedDemand }
        }
        lowerSince = nil
        appliedDemand = next
        return next
    }

    package init(plan: FanPlan, driver: any FanDriver) {
        self.plan = plan
        self.driver = driver
    }

    package func step(replacing replacement: FanPlan? = nil, at now: ContinuousClock.Instant = .now) throws {
        do {
            if let replacement {
                guard replacement.mode == plan.mode, replacement.valid else { throw FanFailure.invalid }
                plan = replacement
            }
            try update(at: now)
        } catch {
            try restore()
            throw error
        }
    }

    private func update(at now: ContinuousClock.Instant) throws {
        guard plan.valid, plan.mode != .automatic else { throw FanFailure.invalid }
        // 全停时没有已接管的电机，只探测起转；首次写入和所有手动心跳仍须完整热检查。
        if plan.mode == .boost, !manual, !cooling, try driver.bothStoppedInAutomaticMode() { return }
        let sample = try driver.read()
        guard let heat = sample.hottest, (10...125).contains(heat) else { throw FanFailure.sensor }
        guard sample.fans.map(\.index) == [0, 1], sample.modes.count == 2 else { throw FanFailure.unsupported }
        // 温度和两只转速传感器都必须可信；不能把无效读数当成可恢复的温度波动。
        for fan in sample.fans {
            guard let low = fan.minRPM, let high = fan.maxRPM, let rpm = fan.rpm, let target = fan.targetRPM,
                  (1000...5000).contains(low), (5000...10000).contains(high), low < high,
                  (0...high + 500).contains(rpm), (0...high + 1).contains(target) else { throw FanFailure.sensor }
        }
        if plan.mode == .boost {
            for index in sample.modes.indices where owned[index] == nil && sample.modes[index] != 0 {
                throw FanFailure.occupied
            }
        }
        let demand = stabilized(plan.demand(temperature: heat, pressure: sample.pressure), at: now)
        if demand == .system {
            guard plan.mode == .boost else { throw FanFailure.overheat }
            // 交还硬件，不取消用户的增强意图。释放失败、传感器异常等仍由原故障路径终止。
            if !cooling {
                try restore()
                Self.log.notice("Boost suspended: peak=\(heat) pressure=\(sample.pressure.rawValue)")
                cooling = true
            }
            return
        }
        if cooling {
            cooling = false
            // 使用本拍系统的最新目标；不会拿上一次手动写入的目标继续叠加。
            Self.log.notice("Boost resumed: peak=\(heat)")
        }
        var pending: [Command] = []
        for fan in sample.fans {
            guard let low = fan.minRPM, let high = fan.maxRPM, let rpm = fan.rpm, let target = fan.targetRPM else { throw FanFailure.sensor }
            if plan.mode == .fixed && !(low...high).contains(plan.fixedRPM) { throw FanFailure.invalid }
            let i = fan.index
            let baseline: FanReading
            if var command = owned[i] {
                baseline = command.baseline
                guard low == baseline.minRPM, high == baseline.maxRPM else { throw FanFailure.sensor }
                do { try command.verify(mode: sample.modes[i], target: target, actual: rpm, now: now) }
                catch {
                    let elapsed = (now - command.issued).components.seconds
                    Self.log.error("\(String(describing: error), privacy: .public) fan=\(i) mode=\(sample.modes[i]) requested=\(command.rpm) target=\(target) actual=\(rpm) elapsed=\(elapsed)s")
                    throw error
                }
                owned[i] = command
            } else {
                guard sample.modes[i] == 0 else { throw FanFailure.occupied }
                if plan.mode == .boost && (rpm == 0 || target == 0) { continue }
                baseline = fan
            }
            // 原地调节也必须重新检查温度和硬件范围；增强始终按最初的系统目标计算。
            guard let desired = plan.target(for: baseline, demand: demand) else { throw FanFailure.invalid }
            if heat >= 80, desired + 1 < (baseline.targetRPM ?? 0) { throw FanFailure.overheat }
            if owned[i]?.rpm != Int(desired) {
                pending.append(Command(baseline: baseline, desired: Int(desired), actual: rpm, now: now, previous: owned[i]))
            }
        }
        for command in pending {
            let i = command.baseline.index
            if owned[i] == nil {
                guard try driver.mode(i) == 0 else { throw FanFailure.occupied }
                // 写调用即使报错也可能已生效，因此写之前就登记回滚责任。
                owned[i] = command
                try driver.setManual(true, index: i)
            }
            guard try driver.mode(i) == 1 else {
                Self.log.error("Manual mode not confirmed fan=\(i) requested=\(command.rpm)")
                throw FanFailure.modeLost
            }
            try driver.setRPM(command.rpm, index: i)
            owned[i] = command
            Self.log.notice("Applied fan=\(i) requested=\(command.rpm) initial=\(sample.fans[i].rpm ?? -1)")
        }
    }

    /// 正常结束只释放本次控制的风扇；只有显式恢复请求才检查全部风扇。
    package func restore(all: Bool = false) throws {
        var failed = false
        for index in all ? [0, 1] : owned.keys.sorted() {
            if (try? driver.mode(index)) != 0 { try? driver.setManual(false, index: index) }
            if (try? driver.mode(index)) == 0 { owned[index] = nil }
            else { failed = true }
        }
        if failed { throw FanFailure.restoration }
    }
}
