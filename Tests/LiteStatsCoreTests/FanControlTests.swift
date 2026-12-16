import Foundation
import Darwin
import Testing
import Security
@testable import LiteStatsCore

/// No AppleSMC connection is created by this suite.
private final class FakeFans: FanDriver {
    let layout: FanLayout
    var modes: [Int]
    var targets: [Int]
    var measured: [Int]
    var maxRPM = 7826.0
    init(_ layout: FanLayout = .dual) {
        self.layout = layout
        modes = layout.indices.map { _ in 0 }
        targets = layout.indices.map { 3500 + 200 * $0 }
        measured = targets
    }
    var heat: Double? = 60
    var pressure: ProcessInfo.ThermalState = .nominal
    var failMode: Int?
    var failWrite: Int?
    var refuseRecovery: Int?
    var ignoreRPM = false
    var stalled = false
    var mutations = 0
    var limitsChanged = false
    var fullReads = 0
    func allStoppedInAutomaticMode() throws -> Bool {
        measured.allSatisfy { $0 == 0 } && modes.allSatisfy { $0 == 0 }
    }
    func read() throws -> FanSample {
        fullReads += 1
        let fans = measured.indices.map { i in
            FanReading(index: i, rpm: Double(measured[i]), minRPM: limitsChanged ? 2400 : 2317,
                       maxRPM: maxRPM, targetRPM: Double(targets[i]))
        }
        return FanSample(fans: fans, modes: modes, hottest: heat, pressure: pressure)
    }
    func mode(_ index: Int) throws -> Int { modes[index] }
    func setManual(_ manual: Bool, index: Int) throws {
        mutations += 1
        if !manual, refuseRecovery == index { throw FanFailure.write }
        modes[index] = manual ? 1 : 0
        if manual, failMode == index { throw FanFailure.write }
    }
    func setRPM(_ rpm: Int, index: Int) throws {
        mutations += 1
        if failWrite == index { throw FanFailure.write }
        if ignoreRPM { return }
        targets[index] = rpm
        if !stalled { measured[index] = rpm }
    }
}

@Suite("风扇控制（模拟硬件）")
struct FanControlTests {
    private func make(_ fans: FakeFans, mode: FanPlan.Mode = .fixed, rpm: Double = 3200) -> FanGovernor {
        var plan = FanPlan()
        plan.mode = mode; plan.fixedRPM = rpm
        return FanGovernor(plan: plan, driver: fans)
    }

    @Test func exactModelAndFanCountMustAgree() throws {
        #expect(FanLayout(model: "Mac18,1") == .single)
        #expect(FanLayout(model: "Mac17,9") == .dual)
        #expect(FanLayout(model: "Mac18,10") == nil)
        #expect(FanLayout(model: "unknown") == nil)
        try FanLayout.single.checkCount(1)
        try FanLayout.dual.checkCount(2)
        #expect(throws: FanFailure.unsupported) { try FanLayout.single.checkCount(2) }
        #expect(throws: FanFailure.unsupported) { try FanLayout.dual.checkCount(1) }
        #expect(throws: FanFailure.unsupported) { try FanLayout.single.checkCount(0) }
    }

    @Test func appleSiliconProfilesRequireConsistentModeKeys() throws {
        for id in ["MacBookPro17,1", "Mac14,7", "Mac15,3", "Mac16,1", "Mac17,2", "Mac18,1"] {
            #expect(FanLayout(model: id) == .single)
        }
        for id in ["MacBookPro18,3", "Mac14,10", "Mac15,6", "Mac16,5", "Mac17,7", "Mac17,12"] {
            #expect(FanLayout(model: id) == .dual)
        }
        for id in ["MacBookAir10,1", "MacBookPro16,1", "Mac14,2", "Mac16,10", "Mac17,1"] {
            #expect(FanLayout(model: id) == nil)
        }
        #expect(try FanLayout.single.modeKeys { $0 == "F0Md" } == ["F0Md"])
        #expect(try FanLayout.dual.modeKeys { $0.hasSuffix("md") } == ["F0md", "F1md"])
        for keys in [["F0md"], ["F0Md", "F1md"], ["F0md", "F0Md", "F1md"]] {
            #expect(throws: FanFailure.unsupported) { try FanLayout.dual.modeKeys(hasKey: keys.contains) }
        }
        for name in ["pACC MTR Temp Sensor0", "eACC MTR Temp Sensor2", "PMU tdie3"] {
            #expect(ThermalClassifier.group(for: name) == .cpu && ThermalClassifier.isChipTemperature(name))
        }
        #expect(!ThermalClassifier.isChipTemperature("PMU tdev2"))
    }

    @Test func singleFanBoostWaitsAndUsesDeviceLimit() throws {
        let hw = FakeFans(.single)
        hw.maxRPM = 7300; hw.measured = [0]; hw.targets = [0]
        let control = make(hw, mode: .boost)
        try control.step()
        #expect(hw.mutations == 0 && !control.manual)
        hw.measured = [3000]; hw.targets = [3200]
        try control.step()
        #expect(hw.modes == [1] && hw.targets == [4000])
        hw.heat = 98
        try control.step()
        #expect(hw.targets == [7300] && hw.mutations == 3)
        hw.pressure = .critical
        try control.step()
        #expect(control.cooling && hw.modes == [0])
    }

    @Test func singleFanFixedAndExplicitRestoreNeverAddressSecondFan() throws {
        let hw = FakeFans(.single)
        let control = make(hw, rpm: 4500)
        try control.step()
        #expect(hw.targets == [4500] && hw.modes == [1])
        try control.restore()
        #expect(hw.modes == [0])
        hw.modes = [1]
        try control.restore(all: true)
        #expect(hw.modes == [0] && hw.mutations == 4)
        hw.failWrite = 0
        #expect(throws: FanFailure.write) { try control.step() }
        #expect(hw.modes == [0] && !control.manual)
    }

    @Test func missingOrExtraFanIsNotAChangeOfLayout() throws {
        for layout in [FanLayout.single, .dual] {
            let hw = FakeFans(layout)
            hw.measured = layout == .single ? [3000, 4000] : [3000]
            hw.targets = hw.measured
            hw.modes = hw.measured.map { _ in 0 }
            #expect(throws: FanFailure.unsupported) { try make(hw).step() }
            #expect(hw.mutations == 0)
        }
        let hw = FakeFans(.dual)
        let control = make(hw)
        try control.step()
        hw.measured = [3200]
        #expect(throws: FanFailure.unsupported) { try control.step() }
        #expect(hw.modes == [0, 0])
    }

    @Test func singleFanRejectsMissingThermalDataOrInvalidMode() throws {
        let hw = FakeFans(.single)
        hw.heat = nil
        #expect(throws: FanFailure.sensor) { try make(hw).step() }
        hw.heat = 65; hw.modes = [2]
        #expect(throws: FanFailure.unsupported) { try make(hw).step() }
        #expect(hw.mutations == 0)
    }

    @Test func noTakeoverForInvalidOperation() throws {
        let hw = FakeFans()
        #expect(throws: FanFailure.invalid) { try make(hw, rpm: 1200).step() }
        #expect(throws: FanFailure.invalid) { try make(hw, rpm: 9300).step() }
        #expect(throws: FanFailure.invalid) { try make(hw, mode: .automatic).step() }
        hw.modes[1] = 1
        #expect(throws: FanFailure.occupied) { try make(hw).step() }
        #expect(hw.mutations == 0 && hw.modes == [0, 1])
        #expect(!FanRequest(plan: FanPlan(), seconds: 86400).valid)
    }

    @Test func boostIsNotCompounded() throws {
        let hw = FakeFans()
        let control = make(hw, mode: .boost)
        try control.step()
        let first = hw.targets
        #expect(first == [4375, 4625])
        for _ in 0..<12 { try control.step() }
        #expect(hw.targets == first && hw.mutations == 4)
        try control.restore()
        #expect(hw.modes == [0, 0] && !control.manual)
    }

    @Test func boostWaitsForEachSystemFanAndCapsAtMaximum() throws {
        let hw = FakeFans()
        hw.targets = [2317, 0]; hw.measured = [0, 2300]
        let control = make(hw, mode: .boost)
        try control.step()
        #expect(!control.manual && hw.mutations == 0)
        hw.targets[1] = 7000
        try control.step()
        #expect(hw.modes == [0, 1] && hw.targets == [2317, 7826] && hw.mutations == 2)
        hw.targets[0] = 3200; hw.measured[0] = 3100
        try control.step()
        #expect(hw.modes == [1, 1] && hw.targets == [4000, 7826] && hw.mutations == 4)
        try control.restore()
        #expect(hw.modes == [0, 0])
    }

    @Test func idleBoostSkipsThermalSweepButRechecksBeforeFirstWrite() throws {
        let hw = FakeFans()
        hw.measured = [0, 0]
        let control = make(hw, mode: .boost)
        for _ in 0..<10 { try control.step() }
        #expect(hw.fullReads == 0 && hw.mutations == 0)
        hw.pressure = .critical; hw.measured[0] = 2500
        try control.step()
        #expect(control.cooling && !control.manual && hw.fullReads == 1 && hw.mutations == 0)
    }

    @Test func boostStartsAtMaximumWhenAlreadyHot() throws {
        let hw = FakeFans()
        hw.targets = [5000, 5000]; hw.measured = hw.targets; hw.heat = 98
        let control = make(hw, mode: .boost)
        try control.step()
        #expect(hw.targets == [7826, 7826] && control.manual && !control.cooling)
        var plan = FanPlan(); plan.mode = .boost; plan.boost = 10
        try control.step(replacing: plan)
        #expect(hw.mutations == 4 && hw.targets == [7826, 7826])
        try control.restore()
    }

    @Test func boostEscalatesWithoutCompoundingOrChattering() throws {
        let hw = FakeFans()
        hw.targets = [5000, 6000]; hw.measured = hw.targets
        let control = make(hw, mode: .boost)
        let t = ContinuousClock.now
        try control.step(at: t)
        #expect(hw.targets == [6250, 7500])
        hw.heat = 90
        try control.step(at: t + .seconds(1))
        #expect(hw.targets == [7044, 7500])
        hw.heat = 98
        try control.step(at: t + .seconds(2))
        #expect(hw.targets == [7826, 7826] && hw.modes == [1, 1])
        for tick in 3...12 {
            hw.heat = tick.isMultiple(of: 2) ? 95 : 94
            try control.step(at: t + .seconds(tick))
        }
        #expect(hw.mutations == 7)
        hw.heat = 78
        try control.step(at: t + .seconds(13))
        try control.step(at: t + .seconds(17))
        #expect(hw.targets == [7826, 7826])
        try control.step(at: t + .seconds(18))
        #expect(hw.targets == [6250, 7500] && hw.modes == [1, 1])
        try control.restore()
    }

    @Test func seriousBoostRespectsStoppedFansAndCriticalRelease() throws {
        let hw = FakeFans()
        let control = make(hw, mode: .boost)
        let t = ContinuousClock.now
        hw.measured[0] = 0; hw.pressure = .serious
        try control.step(at: t)
        #expect(hw.targets == [3500, 7826] && hw.modes == [0, 1])
        hw.pressure = .critical
        try control.step(at: t + .seconds(1))
        #expect(hw.modes == [0, 0] && control.cooling)
        hw.pressure = .fair; hw.heat = 98; hw.measured = [5000, 5000]; hw.targets = hw.measured
        for tick in 2...7 { try control.step(at: t + .seconds(tick)) }
        #expect(hw.targets == [7826, 7826] && hw.modes == [1, 1] && !control.cooling)
        try control.restore()
    }

    @Test func thermalStepsDoNotRestartFaultDeadlines() throws {
        for stalled in [false, true] {
            let hw = FakeFans()
            hw.stalled = stalled; hw.ignoreRPM = !stalled
            let control = make(hw, mode: .boost)
            let t = ContinuousClock.now
            hw.heat = 90
            try control.step(at: t)
            hw.heat = 98
            try control.step(at: t + .seconds(1))
            hw.heat = 91
            let deadline = stalled ? 8 : 3
            for tick in 2..<deadline { try control.step(at: t + .seconds(tick)) }
            #expect(throws: stalled ? FanFailure.stalled : .targetRejected) {
                try control.step(at: t + .seconds(deadline))
            }
            #expect(hw.modes == [0, 0])
        }
    }

    @Test func highHeatWriteFailureReleasesBothFans() throws {
        let hw = FakeFans()
        let control = make(hw, mode: .boost)
        try control.step()
        hw.heat = 98; hw.failWrite = 1
        #expect(throws: FanFailure.write) { try control.step() }
        #expect(hw.modes == [0, 0] && !control.manual)
    }

    @Test func fixedTargetCannotUndercutKnownHotSystemTarget() throws {
        let hw = FakeFans()
        hw.targets = [5000, 6000]; hw.measured = hw.targets
        let control = make(hw, rpm: 5000)
        try control.step()
        hw.heat = 80
        #expect(throws: FanFailure.overheat) { try control.step() }
        #expect(hw.modes == [0, 0])
    }

    @Test func boostReturnsToSystemThenRebasesOnFreshTargets() throws {
        let hw = FakeFans()
        let control = make(hw, mode: .boost)
        let t = ContinuousClock.now
        try control.step(at: t)
        #expect(hw.targets == [4375, 4625])
        hw.pressure = .critical
        try control.step(at: t + .seconds(1))
        #expect(control.cooling && hw.modes == [0, 0] && !control.manual)
        hw.targets = [4500, 0]; hw.measured = [4498, 0]
        hw.pressure = .nominal
        try control.step(at: t + .seconds(2))
        hw.pressure = .critical
        try control.step(at: t + .seconds(6))
        hw.pressure = .fair
        for tick in 7...11 { try control.step(at: t + .seconds(tick)) }
        #expect(control.cooling && hw.mutations == 6)
        try control.step(at: t + .seconds(12))
        #expect(!control.cooling && hw.modes == [1, 0] && hw.targets == [5625, 0])
        try control.restore()
    }

    @Test func coolingKeepsLatestBoostAndWaitsForSystemSpinUp() throws {
        let hw = FakeFans()
        let control = make(hw, mode: .boost)
        let t = ContinuousClock.now
        hw.pressure = .critical
        try control.step(at: t)
        var plan = FanPlan(); plan.mode = .boost; plan.boost = 40
        try control.step(replacing: plan, at: t + .seconds(1))
        #expect(control.cooling && hw.mutations == 0)
        hw.pressure = .nominal; hw.targets = [0, 0]; hw.measured = [0, 0]
        for tick in 2...7 { try control.step(at: t + .seconds(tick)) }
        #expect(!control.cooling && !control.manual && hw.mutations == 0)
        hw.targets[1] = 3000; hw.measured[1] = 2800
        try control.step(at: t + .seconds(8))
        #expect(hw.targets == [0, 4200])
        try control.restore()
    }

    @Test func coolingNeverHidesHardwareFaults() throws {
        let hw = FakeFans()
        let control = make(hw, mode: .boost)
        try control.step()
        hw.refuseRecovery = 1; hw.pressure = .critical
        #expect(throws: FanFailure.restoration) { try control.step() }
        #expect(!control.cooling)
        hw.refuseRecovery = nil; try control.restore()
        try control.step()
        hw.heat = nil
        #expect(throws: FanFailure.sensor) { try control.step() }
        #expect(hw.modes == [0, 0])
    }

    @Test func boostDoesNotTouchAnotherControllersFan() throws {
        let hw = FakeFans()
        hw.measured[1] = 0
        let control = make(hw, mode: .boost)
        try control.step()
        hw.modes[1] = 1
        #expect(throws: FanFailure.occupied) { try control.step() }
        #expect(hw.modes == [0, 1] && hw.mutations == 3)
    }

    @Test func delayedTakeoverFailureReleasesFirstFan() throws {
        let hw = FakeFans()
        hw.measured[1] = 0
        let control = make(hw, mode: .boost)
        try control.step()
        #expect(hw.modes == [1, 0])
        hw.measured[1] = 2500; hw.failWrite = 1
        #expect(throws: FanFailure.write) { try control.step() }
        #expect(hw.modes == [0, 0] && !control.manual)
    }

    @Test func fixedUsesWholeHundredsAndCanStartStoppedFans() throws {
        let hw = FakeFans()
        hw.measured = [0, 0]; hw.targets = [0, 0]
        let range = try #require(FanPlan.fixedRange(for: hw.read().fans))
        #expect(range == 2400...7800)
        #expect(FanPlan.snappedRPM(3694, in: range) == 3700)
        #expect(FanPlan.snappedRPM(2317, in: range) == 2400)
        #expect(FanPlan.snappedRPM(7826, in: range) == 7800)
        #expect(throws: FanFailure.invalid) { try make(hw, rpm: 3694).step() }
        let control = make(hw, rpm: 3700)
        try control.step()
        #expect(hw.targets == [3700, 3700])
        try control.restore()
    }

    @Test func durationOptionsAndDefault() {
        let start = ContinuousClock.now
        let plan = FanPlan()
        #expect(FanRequest(plan: plan).deadline(from: start) == nil)
        for seconds in [300, 600, 1800] {
            let request = FanRequest(plan: plan, seconds: seconds)
            #expect(request.valid)
            #expect(request.deadline(from: start) == start.advanced(by: .seconds(seconds)))
        }
        for invalid in [-1, 1, 60, 900, 1801, Int.max] {
            #expect(!FanRequest(plan: plan, seconds: invalid).valid)
        }
    }

    @Test func fixedLoweringExitsOnHeatOrSensorLoss() throws {
        for failure in [FanFailure.overheat, .sensor] {
            let hw = FakeFans()
            let control = make(hw)
            try control.step()
            #expect(hw.targets == [3200, 3200] && control.manual)
            hw.heat = failure == .sensor ? nil : 90
            #expect(throws: failure) { try control.step() }
            #expect(hw.modes == [0, 0])
        }
        let hw = FakeFans()
        let control = make(hw)
        try control.step()
        hw.pressure = .serious
        #expect(throws: FanFailure.overheat) { try control.step() }
        #expect(hw.modes == [0, 0])
    }

    @Test func failureOnSecondFanRollsBackBoth() throws {
        for failOnMode in [true, false] {
            let hw = FakeFans()
            if failOnMode { hw.failMode = 1 } else { hw.failWrite = 1 }
            let control = make(hw)
            #expect(throws: FanFailure.write) { try control.step() }
            #expect(hw.modes == [0, 0] && !control.manual)
        }
    }

    @Test func silentWriteOrMotorFailureTriggersRecovery() throws {
        for stalled in [false, true] {
            let hw = FakeFans()
            hw.ignoreRPM = !stalled; hw.stalled = stalled
            let control = make(hw, rpm: 6700)
            let start = ContinuousClock.now
            try control.step(at: start)
            let limit = stalled ? 8 : 3
            for second in 1..<limit { try control.step(at: start + .seconds(second)) }
            #expect(throws: stalled ? FanFailure.stalled : .targetRejected) {
                try control.step(at: start + .seconds(limit))
            }
            #expect(hw.modes == [0, 0])
        }
    }

    @Test func slowRampCanPassEightSecondsInEitherDirection() throws {
        for rising in [true, false] {
            let hw = FakeFans()
            hw.stalled = true
            hw.measured = rising ? [0, 0] : [7800, 7800]
            let control = make(hw, rpm: rising ? 6000 : 2400)
            let start = ContinuousClock.now
            try control.step(at: start)
            for second in 1...12 {
                let actual = rising ? second * 500 : 7800 - second * 450
                hw.measured = [actual, actual]
                try control.step(at: start + .seconds(second))
            }
            #expect(control.manual && hw.mutations == 4)
            try control.restore()
        }
    }

    @Test func noiseIsNotProgressAndSlowDriftHasAHardDeadline() throws {
        for drifting in [false, true] {
            let hw = FakeFans()
            hw.stalled = true
            hw.measured = [0, 0]
            let control = make(hw, rpm: 6000)
            let start = ContinuousClock.now
            try control.step(at: start)
            let limit = drifting ? 15 : 8
            for second in 1..<limit {
                let rpm = drifting ? second * 120 : second * 5
                hw.measured = [rpm, rpm]
                try control.step(at: start + .seconds(second))
            }
            #expect(throws: drifting ? FanFailure.rampTimeout : .stalled) {
                try control.step(at: start + .seconds(limit))
            }
            #expect(hw.modes == [0, 0])
        }
    }

    @Test func modeLossIsNotReportedAsSlowMotor() throws {
        let hw = FakeFans()
        let control = make(hw)
        try control.step()
        hw.modes[0] = 0
        #expect(throws: FanFailure.modeLost) { try control.step() }
        #expect(hw.modes == [0, 0])
    }

    @Test func hotAdjustmentUsesOriginalBaselineAndNoModeWrites() throws {
        for mode in [FanPlan.Mode.boost, .fixed] {
            let hw = FakeFans()
            let control = make(hw, mode: mode)
            try control.step()
            var changed = FanPlan(); changed.mode = mode; changed.boost = 50; changed.fixedRPM = 6000
            try control.step(replacing: changed)
            try control.step()
            #expect(hw.targets == (mode == .boost ? [5250, 5550] : [6000, 6000]))
            #expect(hw.mutations == 6 && hw.modes == [1, 1])
            try control.restore()
        }
    }

    @Test func hotAdjustmentPreservesThermalProtectionAndRollback() throws {
        for failWrite in [true, false] {
            let hw = FakeFans()
            let control = make(hw, rpm: 5000)
            try control.step()
            if failWrite { hw.failWrite = 1 } else { hw.heat = 81 }
            var changed = FanPlan(); changed.mode = .fixed; changed.fixedRPM = 3100
            #expect(throws: failWrite ? FanFailure.write : .overheat) { try control.step(replacing: changed) }
            #expect(hw.modes == [0, 0])
        }
    }

    @Test func recoveryIsIndependentAndRetriable() throws {
        let hw = FakeFans()
        let control = make(hw)
        try control.step()
        hw.refuseRecovery = 0
        #expect(throws: FanFailure.restoration) { try control.restore() }
        #expect(hw.modes == [1, 0] && control.manual)
        hw.refuseRecovery = nil
        try control.restore()
        #expect(hw.modes == [0, 0] && !control.manual)
        hw.modes = [1, 1]
        try control.restore(all: true)
        #expect(hw.modes == [0, 0])
    }

    @Test func anonymousChannelDetectsDisconnect() throws {
        let (app, handle) = try FanChannel.pair()
        let client = handle.fileDescriptor
        #expect(FanChannel.send(FanChannel.pulse, to: app))
        #expect(try FanChannel.read(client) == FanChannel.pulse)
        close(app)
        #expect(throws: FanFailure.invalid) { _ = try FanChannel.read(client) }
        try handle.close()
    }
}

@Suite("风扇授权会话（隔离通道）")
struct FanLeaseTests {
    private func run(_ send: (Int32) -> Void, mode: FanPlan.Mode = .fixed, layout: FanLayout = .dual,
                     stopped: Bool = false, critical: Bool = false) throws -> (String, [Int], Int) {
        var pair = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let app = pair[0], helper = pair[1]
        defer { close(helper) }
        try #require(FanChannel.configure(helper))
        var plan = FanPlan(); plan.mode = mode
        let hw = FakeFans(layout)
        if stopped { hw.measured = layout.indices.map { _ in 0 } }
        if critical { hw.pressure = .critical }
        if mode == .automatic { hw.modes = layout.indices.map { _ in 1 } }
        send(app)
        defer { close(app) }
        let outcome = try FanLease.run(request: FanRequest(plan: plan), driver: hw, fd: helper)
        return (outcome, hw.modes, hw.mutations)
    }

    @Test func noValidHeartbeatNeverTakesControl() throws {
        let (_, modes, writes) = try run { _ = FanChannel.send(255, to: $0) }
        #expect(modes == [0, 0] && writes == 0)
    }

    @Test func lostHeartbeatReleasesBothFans() throws {
        let (result, modes, writes) = try run { _ = FanChannel.send(FanChannel.pulse, to: $0) }
        #expect(result == "stopped" && modes == [0, 0] && writes == 6)
    }

    @Test(arguments: [FanLayout.single, .dual])
    func disconnectAfterSuccessfulTakeover(layout: FanLayout) throws {
        let (outcome, modes, writes) = try run({ fd in
            DispatchQueue.global().async {
                guard (try? FanChannel.read(fd)) == FanChannel.ready else { return }
                _ = FanChannel.send(FanChannel.pulse, to: fd)
                if (try? FanChannel.read(fd)) == FanChannel.manual { shutdown(fd, SHUT_RDWR) }
            }
        }, layout: layout)
        #expect(outcome == "stopped" && modes == layout.indices.map { _ in 0 } && writes == 3 * layout.indices.count)
    }

    @Test func waitingLeaseNeverForcesStartup() throws {
        let (outcome, modes, writes) = try run({ fd in
            DispatchQueue.global().async {
                guard (try? FanChannel.read(fd)) == FanChannel.ready else { return }
                _ = FanChannel.send(FanChannel.pulse, to: fd)
                #expect((try? FanChannel.read(fd)) == FanChannel.waiting)
                shutdown(fd, SHUT_RDWR)
            }
        }, mode: .boost, stopped: true)
        #expect(outcome == "stopped" && modes == [0, 0] && writes == 0)
    }

    @Test func adjustmentUsesDedicatedReplyAndDoesNotRestartLease() throws {
        var plan = FanPlan(); plan.mode = .fixed
        let initial = FanRequest(plan: plan)
        plan.fixedRPM = 6000
        let byte = try #require(FanChannel.adjustment(from: initial, to: FanRequest(plan: plan)))
        #expect(try FanChannel.adjustedPlan(byte, request: initial) == plan)
        #expect(FanChannel.adjustment(from: initial, to: FanRequest(plan: plan, seconds: 300)) == nil)
        #expect(throws: FanFailure.invalid) { try FanChannel.adjustedPlan(byte, request: FanRequest(plan: plan, seconds: 300)) }
        #expect(throws: FanFailure.invalid) { try FanChannel.adjustedPlan(255, request: initial) }
        plan.mode = .boost
        #expect(FanChannel.adjustment(from: initial, to: FanRequest(plan: plan)) == nil)
        let (_, initialModes, initialWrites) = try run { _ = FanChannel.send(byte, to: $0) }
        #expect(initialModes == [0, 0] && initialWrites == 0)
        let (outcome, modes, writes) = try run { fd in
            DispatchQueue.global().async {
                guard (try? FanChannel.read(fd)) == FanChannel.ready else { return }
                _ = FanChannel.send(FanChannel.pulse, to: fd)
                guard (try? FanChannel.read(fd)) == FanChannel.manual else { return }
                _ = FanChannel.send(byte, to: fd)
                #expect((try? FanChannel.read(fd)) == FanChannel.updatedManual)
                shutdown(fd, SHUT_RDWR)
            }
        }
        #expect(outcome == "stopped" && modes == [0, 0] && writes == 8)
    }

    @Test func boostLeaseCanBeAdjustedAndCancelledWhileCooling() throws {
        var plan = FanPlan(); plan.mode = .boost
        let initial = FanRequest(plan: plan)
        plan.boost = 45
        let byte = try #require(FanChannel.adjustment(from: initial, to: FanRequest(plan: plan)))
        let (result, modes, writes) = try run({ fd in
            DispatchQueue.global().async {
                guard (try? FanChannel.read(fd)) == FanChannel.ready else { return }
                _ = FanChannel.send(FanChannel.pulse, to: fd)
                #expect((try? FanChannel.read(fd)) == FanChannel.cooling)
                _ = FanChannel.send(byte, to: fd)
                #expect((try? FanChannel.read(fd)) == FanChannel.updatedCooling)
                shutdown(fd, SHUT_RDWR)
            }
        }, mode: .boost, critical: true)
        #expect(result == "stopped" && modes == [0, 0] && writes == 0)
    }

    @Test func explicitRestoreDoesNotSetTargets() throws {
        let (outcome, modes, writes) = try run({ _ = FanChannel.send(FanChannel.pulse, to: $0) }, mode: .automatic)
        #expect(outcome == "automatic" && modes == [0, 0] && writes == 2)
    }
}

/// 用匿名 XPC 端点验证序列化、FD 传递、应答及长会话的互斥停止，全程无系统服务或硬件写入。
private final class MockFanEndpoint: NSObject, NSXPCListenerDelegate, FanService, @unchecked Sendable {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: FanService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func start(_ data: Data, channel: FileHandle, reply: @escaping (String) -> Void) {
        do {
            let request = try JSONDecoder().decode(FanRequest.self, from: data)
            let hw = FakeFans()
            let result = try FanLease.run(request: request, driver: hw, fd: channel.fileDescriptor)
            reply(hw.modes == [0, 0] && hw.mutations == 6 ? result : "unexpected")
        } catch { reply("error") }
    }
}

@Suite("风扇授权复用（本地 XPC）")
struct FanXPCTests {
    @Test func multipleSessionsOnOneService() throws {
        var running: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        try #require(SecCodeCopySelf([], &running) == errSecSuccess)
        let current = try #require(running)
        try #require(SecCodeCopyStaticCode(current, [], &code) == errSecSuccess)
        let executable = try #require(code)
        try #require(SecCodeCopySigningInformation(executable, [], &info) == errSecSuccess)
        let bytes = try #require((info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data)
        let hash = bytes.map { String(format: "%02x", $0) }.joined()
        let listener = NSXPCListener.anonymous()
        listener.setConnectionCodeSigningRequirement("cdhash H\"\(hash)\"")
        let endpoint = MockFanEndpoint()
        listener.delegate = endpoint
        listener.resume()
        defer { listener.invalidate(); withExtendedLifetime(endpoint) {} }
        for mode in [FanPlan.Mode.boost, .fixed] {
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
            connection.setCodeSigningRequirement("cdhash H\"\(hash)\"")
            connection.remoteObjectInterface = NSXPCInterface(with: FanService.self)
            connection.resume()
            defer { connection.invalidate() }
            let (fd, channel) = try FanChannel.pair()
            defer { close(fd) }
            let semaphore = DispatchSemaphore(value: 0)
            let service = try #require(connection.remoteObjectProxyWithErrorHandler { _ in
                Issue.record("XPC transport failed"); semaphore.signal()
            } as? FanService)
            var plan = FanPlan(); plan.mode = mode
            let data = try JSONEncoder().encode(FanRequest(plan: plan))
            service.start(data, channel: channel) { result in
                #expect(result == "stopped")
                semaphore.signal()
            }
            func receive() throws -> UInt8? {
                var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, 2500) > 0 else { return nil }
                return try FanChannel.read(fd)
            }
            try #require(try receive() == FanChannel.ready)
            #expect(FanChannel.send(FanChannel.pulse, to: fd))
            #expect(try receive() == FanChannel.manual)
            shutdown(fd, SHUT_RDWR)
            #expect(semaphore.wait(timeout: .now() + 3) == .success)
        }
    }
}


@Suite("睡眠与唤醒策略")
struct FanWakeTests {
    @Test func waitsForBothSignalsAndResumesOnlyOnce() {
        for mode in [FanPlan.Mode.fixed, .boost] {
            for wakeFirst in [true, false] {
                var policy = FanWakePolicy()
                var plan = FanPlan(); plan.mode = mode
                let request = FanRequest(plan: plan)
                policy.suspend(active: request)
                policy.suspend(active: nil)
                if wakeFirst { policy.wake() } else { policy.didRelease(success: true) }
                #expect(policy.take() == nil)
                if wakeFirst { policy.didRelease(success: true) } else { policy.wake() }
                #expect(policy.take() == request)
                policy.wake()
                #expect(policy.take() == nil)
            }
        }
    }

    @Test func noRetryForFaultsTimersOrInactiveSessions() {
        var plan = FanPlan(); plan.mode = .boost
        for active in [nil, FanRequest(plan: FanPlan()), FanRequest(plan: plan, seconds: 600), FanRequest(plan: plan)] {
            var policy = FanWakePolicy()
            policy.suspend(active: active)
            policy.didRelease(success: active?.plan.mode != .boost || active?.seconds != 0)
            policy.wake()
            #expect(policy.take() == nil)
        }
    }
}
