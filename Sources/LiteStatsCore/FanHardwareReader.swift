import Darwin
import Foundation

/// 机型决定允许访问的风扇，不能把双扇漏读误判为单扇。布局不接受客户端传参。
package enum FanLayout: Sendable {
    case single, dual

    // 只匹配明确的 MacBook Pro 标识符；Air、Intel、台式机及未知型号不尝试写入。
    init?(model: String) {
        switch model {
        case "MacBookPro17,1", "Mac14,7", "Mac15,3", "Mac16,1", "Mac17,2", "Mac18,1":
            self = .single
        case "MacBookPro18,1", "MacBookPro18,2", "MacBookPro18,3", "MacBookPro18,4",
             "Mac14,5", "Mac14,6", "Mac14,9", "Mac14,10",
             "Mac15,6", "Mac15,7", "Mac15,8", "Mac15,9", "Mac15,10", "Mac15,11",
             "Mac16,5", "Mac16,6", "Mac16,7", "Mac16,8",
             "Mac17,6", "Mac17,7", "Mac17,8", "Mac17,9",
             "Mac17,10", "Mac17,11", "Mac17,12", "Mac17,13":
            self = .dual
        default: return nil
        }
    }

    // 不同代际模式键大小写不同；只在整套布局一致且无歧义时使用。
    func modeKeys(hasKey: (String) -> Bool) throws -> [String] {
        let keys = try indices.map { index in
            let found = ["F\(index)md", "F\(index)Md"].filter(hasKey)
            guard found.count == 1 else { throw FanFailure.unsupported }
            return found[0]
        }
        guard Set(keys.map { $0.suffix(2) }).count == 1 else { throw FanFailure.unsupported }
        return keys
    }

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
    package static let layout = FanLayout(model: model)
    package static var supported: Bool { layout != nil }
}

/// 授权前检查、只读诊断和特权服务共用读取逻辑。写入只在 Helper 中实现。
package final class FanHardwareReader {
    private let smc: SMCReader
    private let thermal = FanThermometer()
    package let layout: FanLayout
    package let modeKeys: [String]
    package private(set) var limits: [ClosedRange<Double>] = []

    package init(smc: SMCReader = SMCReader()) throws {
        guard let layout = FanCompatibility.layout,
              MemoryLayout<SMCKeyData>.stride == SMCKeyData.layoutStride,
              smc.ensureOpen(tick: 0) else { throw FanFailure.unsupported }
        self.smc = smc
        self.layout = layout
        try layout.checkCount(smc.checkedFanNumber("FNum", type: "ui8", size: 1))
        modeKeys = try layout.modeKeys { smc.value($0) != nil }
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
        let mode = try smc.checkedFanNumber(modeKeys[index], type: "ui8", size: 1)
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
            ["md", "Md", "Mn", "Mx", "Ac", "Tg"].map { "F\(i)\($0)" }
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
