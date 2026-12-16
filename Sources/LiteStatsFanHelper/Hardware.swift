import Darwin
import Foundation
import LiteStatsCore

/// 不尝试诊断模式、改写最低转速或重试接管。布局和写入边界由本机独立读取。
final class Hardware: FanDriver {
    private let smc: SMCReader
    private let reader: FanHardwareReader
    var layout: FanLayout { reader.layout }

    init() throws {
        let smc = SMCReader()
        self.smc = smc
        reader = try FanHardwareReader(smc: smc)
    }

    func mode(_ index: Int) throws -> Int { try reader.mode(index) }
    func allStoppedInAutomaticMode() throws -> Bool { try reader.allStoppedInAutomaticMode() }
    func read() throws -> FanSample { try reader.read() }

    func setManual(_ manual: Bool, index: Int) throws {
        try write(index: index, mode: manual ? 1 : 0, rpm: nil)
    }

    func setRPM(_ rpm: Int, index: Int) throws {
        guard layout.indices.contains(index), reader.limits[index].contains(Double(rpm)), try mode(index) == 1 else { throw FanFailure.invalid }
        try write(index: index, mode: nil, rpm: Float(rpm))
    }

    private func write(index: Int, mode: UInt8?, rpm: Float?) throws {
        guard geteuid() == 0, layout.indices.contains(index) else { throw FanFailure.invalid }
        var command = SMCKeyData()
        command.data8 = 6
        if let mode {
            command.key = SMCReader.fourCC(reader.modeKeys[index])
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
