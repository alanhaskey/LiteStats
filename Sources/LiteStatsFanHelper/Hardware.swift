import Darwin
import Foundation
import LiteStatsCore

/// 第一版只接受已经核对过的 Mac17,9 双风扇布局。不尝试诊断模式、改写最低转速或重试接管。
final class Hardware: FanDriver {
    private let smc = SMCReader()
    private let thermal = FanThermometer()
    private var limits: [ClosedRange<Double>] = []

    init() throws {
        guard FanCompatibility.supported,
              MemoryLayout<SMCKeyData>.stride == SMCKeyData.layoutStride, smc.ensureOpen(tick: 0),
              try smc.checkedFanNumber("FNum", type: "ui8", size: 1) == 2 else { throw FanFailure.unsupported }
        for i in 0...1 {
            _ = try mode(i)
            let min = try number(i, "Mn"), max = try number(i, "Mx")
            guard (1000...5000).contains(min), (5000...10000).contains(max), min < max else { throw FanFailure.unsupported }
            limits.append(min...max)
        }
    }

    private func number(_ index: Int, _ suffix: String) throws -> Double {
        try smc.checkedFanNumber("F\(index)\(suffix)", type: "flt", size: 4)
    }

    func mode(_ index: Int) throws -> Int {
        guard (0...1).contains(index) else { throw FanFailure.invalid }
        return Int(try smc.checkedFanNumber("F\(index)md", type: "ui8", size: 1))
    }

    func bothStoppedInAutomaticMode() throws -> Bool {
        try number(0, "Ac") == 0 && number(1, "Ac") == 0 && mode(0) == 0 && mode(1) == 0
    }

    func read() throws -> FanSample {
        let start = ContinuousClock.now
        let hottest = try thermal.hottest()
        let fans = try (0...1).map { i in
            FanReading(index: i, rpm: try number(i, "Ac"), minRPM: try number(i, "Mn"),
                       maxRPM: try number(i, "Mx"), targetRPM: try number(i, "Tg"))
        }
        let modes = try [mode(0), mode(1)]
        guard ContinuousClock.now - start < .seconds(1) else { throw FanFailure.sensor }
        return FanSample(fans: fans, modes: modes, hottest: hottest,
                         pressure: ProcessInfo.processInfo.thermalState)
    }

    func setManual(_ manual: Bool, index: Int) throws {
        try write(index: index, mode: manual ? 1 : 0, rpm: nil)
    }

    func setRPM(_ rpm: Int, index: Int) throws {
        guard limits.indices.contains(index), limits[index].contains(Double(rpm)), try mode(index) == 1 else { throw FanFailure.invalid }
        try write(index: index, mode: nil, rpm: Float(rpm))
    }

    private func write(index: Int, mode: UInt8?, rpm: Float?) throws {
        guard geteuid() == 0, (0...1).contains(index) else { throw FanFailure.invalid }
        var command = SMCKeyData()
        command.data8 = 6
        if let mode {
            command.key = SMCReader.fourCC("F\(index)md")
            command.dataSize = 1
            command.bytes.0 = mode
        } else if let rpm {
            command.key = SMCReader.fourCC("F\(index)Tg")
            command.dataSize = 4
            withUnsafeMutableBytes(of: &command.bytes) { $0.storeBytes(of: rpm.bitPattern.littleEndian, as: UInt32.self) }
        } else { throw FanFailure.invalid }
        guard let result = smc.call(&command), result.result == 0 else { throw FanFailure.write }
    }
}
