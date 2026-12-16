import Darwin
import Foundation

/// 机型决定允许访问的风扇，不能把双扇漏读误判为单扇。布局不接受客户端传参。
package enum FanLayout: String, Sendable {
    case single = "Mac18,1"
    case dual = "Mac17,9"

    package var indices: Range<Int> {
        switch self {
        case .single: 0..<1
        case .dual: 0..<2
        }
    }

    package func matches(_ fans: [FanReading]) -> Bool {
        fans.map(\.index).elementsEqual(indices)
    }

    func checkCount(_ count: Double) throws {
        guard count == Double(indices.count) else { throw FanFailure.unsupported }
    }
}

package enum FanCompatibility {
    package static let model: String = {
        var model = [CChar](repeating: 0, count: 128)
        var count = model.count
        guard sysctlbyname("hw.model", &model, &count, nil, 0) == 0 else { return "unknown" }
        return String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()
    package static let layout = FanLayout(rawValue: model)
    package static var supported: Bool { layout != nil }
}

/// 授权前检查、只读诊断和特权服务共用读取逻辑。写入只在 Helper 中实现。
package final class FanHardwareReader {
    private let smc: SMCReader
    private let thermal = FanThermometer()
    package let layout: FanLayout
    package private(set) var limits: [ClosedRange<Double>] = []

    package init(smc: SMCReader = SMCReader()) throws {
        guard let layout = FanCompatibility.layout,
              MemoryLayout<SMCKeyData>.stride == SMCKeyData.layoutStride,
              smc.ensureOpen(tick: 0) else { throw FanFailure.unsupported }
        self.smc = smc
        self.layout = layout
        try layout.checkCount(smc.checkedFanNumber("FNum", type: "ui8", size: 1))
        for i in layout.indices {
            _ = try mode(i)
            let low = try number(i, "Mn"), high = try number(i, "Mx")
            guard FanSample.validLimits(low, high) else { throw FanFailure.unsupported }
            limits.append(low...high)
        }
    }

    private func number(_ index: Int, _ suffix: String) throws -> Double {
        try smc.checkedFanNumber("F\(index)\(suffix)", type: "flt", size: 4)
    }

    package func mode(_ index: Int) throws -> Int {
        guard layout.indices.contains(index) else { throw FanFailure.invalid }
        let mode = try smc.checkedFanNumber("F\(index)md", type: "ui8", size: 1)
        guard mode == 0 || mode == 1 else { throw FanFailure.unsupported }
        return Int(mode)
    }

    package func allStoppedInAutomaticMode() throws -> Bool {
        try layout.indices.allSatisfy { try number($0, "Ac") == 0 && mode($0) == 0 }
    }

    package func read() throws -> FanSample {
        let start = ContinuousClock.now
        let hottest = try thermal.hottest()
        let fans = try layout.indices.map { i in
            FanReading(index: i, rpm: try number(i, "Ac"), minRPM: try number(i, "Mn"),
                       maxRPM: try number(i, "Mx"), targetRPM: try number(i, "Tg"))
        }
        let modes = try layout.indices.map(mode)
        guard ContinuousClock.now - start < .seconds(1) else { throw FanFailure.sensor }
        return FanSample(fans: fans, modes: modes, hottest: hottest,
                         pressure: ProcessInfo.processInfo.thermalState)
    }

    /// 仅供显式 --probe 失败时定位缺失的字段，不枚举其他硬件或设备标识。
    package static func diagnostics() -> String {
        guard let layout = FanCompatibility.layout else { return "no model profile" }
        let smc = SMCReader()
        guard MemoryLayout<SMCKeyData>.stride == SMCKeyData.layoutStride,
              smc.ensureOpen(tick: 0) else { return "SMC unavailable" }
        let keys = ["FNum"] + layout.indices.flatMap { i in
            ["md", "Mn", "Mx", "Ac", "Tg"].map { "F\(i)\($0)" }
        }
        let fields = keys.map { key in
            guard let value = smc.value(key) else { return "\(key)=unavailable" }
            let type = value.type.trimmingCharacters(in: .whitespaces)
            let number = value.number.map { String($0) } ?? "?"
            return "\(key)=\(number)(\(type)/\(value.size))"
        }
        let fresh = (try? FanThermometer().hottest()) != nil
        return fields.joined(separator: " ") + " fresh-temperature=\(fresh)"
    }

    package func probe() throws -> FanSample {
        let sample = try read()
        _ = try sample.validate(for: layout)
        return sample
    }
}
