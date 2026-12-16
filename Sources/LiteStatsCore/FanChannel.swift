import Foundation
import Darwin

/// 由 launchd 按需启动。XPC 只接受风扇计划和会话专用的匿名 socket，不接受命令行或文件路径。
@objc(LiteStatsFanService) package protocol FanService {
    func start(_ data: Data, channel: FileHandle, reply: @escaping (String) -> Void)
}

package enum FanChannel {
    package static let service = "dev.litestats.fans"
    package static let pulse: UInt8 = 1
    package static let manual: UInt8 = 2
    package static let waiting: UInt8 = 3
    package static let ready: UInt8 = 4
    package static let finished: UInt8 = 5

    package static let updatedManual: UInt8 = 6
    package static let updatedWaiting: UInt8 = 7
    package static let cooling: UInt8 = 8
    package static let updatedCooling: UInt8 = 9

    // 同模式、无定时的热更新：单字节携带 1...100 档，不接受原始寄存器值或模式变更。
    private static let adjustmentFlag: UInt8 = 0x80
    package static func adjustment(from old: FanRequest, to new: FanRequest) -> UInt8? {
        guard old.seconds == 0, new.seconds == 0, old.plan.mode == new.plan.mode,
              new.valid, new.plan.mode != .automatic else { return nil }
        let value = new.plan.mode == .fixed ? new.plan.fixedRPM / FanPlan.fixedStep : new.plan.boost
        guard let step = UInt8(exactly: value), (1...100).contains(step) else { return nil }
        return adjustmentFlag | step
    }

    static func adjustedPlan(_ byte: UInt8, request: FanRequest) throws -> FanPlan {
        guard byte > adjustmentFlag, byte <= adjustmentFlag + 100, request.seconds == 0 else { throw FanFailure.invalid }
        var plan = request.plan
        let step = Double(byte - adjustmentFlag)
        switch plan.mode {
        case .automatic: throw FanFailure.invalid
        case .fixed: plan.fixedRPM = step * FanPlan.fixedStep
        case .boost: plan.boost = step
        }
        return plan
    }

    package static func pair() throws -> (app: Int32, helper: FileHandle) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw FanFailure.invalid }
        guard configure(fds[0]), configure(fds[1]) else {
            close(fds[0]); close(fds[1]); throw FanFailure.invalid
        }
        return (fds[0], FileHandle(fileDescriptor: fds[1], closeOnDealloc: true))
    }

    package static func configure(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
            && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
    }

    package static func send(_ value: UInt8, to fd: Int32) -> Bool {
        var byte = value
        return Darwin.send(fd, &byte, 1, 0) == 1
    }

    /// nil 表示当前没有新消息；断开或任何意外错误都必须停止手动控制。
    package static func read(_ fd: Int32) throws -> UInt8? {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, 0)
        if count == 1 { return byte }
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return nil }
        throw FanFailure.invalid
    }
}

/// 只在有效心跳到达后执行一拍；断开、超时和固件异常都汇入同一条回滚路径。
package enum FanLease {
    package static func run(request: FanRequest, driver: any FanDriver, fd: Int32) throws -> String {
        guard request.valid else { throw FanFailure.invalid }
        let governor = FanGovernor(plan: request.plan, driver: driver)
        guard FanChannel.send(FanChannel.ready, to: fd) else { throw FanFailure.invalid }
        let clock = ContinuousClock()
        let deadline = request.deadline(from: clock.now)
        var lastPulse = clock.now
        var outcome = "stopped"
        var started = false
        do {
            while true {
                var timeout: Int32 = 3500
                if let deadline {
                    let left = (deadline - clock.now).components
                    let millis = left.seconds * 1000 + left.attoseconds / 1_000_000_000_000_000
                    guard millis > 0 else { break }
                    timeout = min(timeout, Int32(millis))
                }
                var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, timeout) == 1, event.revents == Int16(POLLIN),
                      clock.now - lastPulse < .seconds(4) else { break }
                if let deadline, clock.now >= deadline { break }
                guard let byte = try? FanChannel.read(fd) else { break }
                let adjustment: FanPlan?
                if byte == FanChannel.pulse { adjustment = nil }
                else if started { adjustment = try FanChannel.adjustedPlan(byte, request: request) }
                else { break }
                lastPulse = clock.now
                if request.plan.mode == .automatic {
                    outcome = "automatic"
                    break
                }
                try governor.step(replacing: adjustment)
                started = true
                // 独立应答，防止客户端把更新前在途的普通心跳当成新目标已写入。
                let reply: UInt8
                if governor.cooling { reply = adjustment == nil ? FanChannel.cooling : FanChannel.updatedCooling }
                else if governor.manual { reply = adjustment == nil ? FanChannel.manual : FanChannel.updatedManual }
                else { reply = adjustment == nil ? FanChannel.waiting : FanChannel.updatedWaiting }
                guard FanChannel.send(reply, to: fd) else { break }
            }
        } catch let issue as FanFailure { outcome = String(describing: issue) }
        catch { outcome = "invalid" }
        // 只重试释放。任何一只风扇未读回自动状态都必须明确报告失败。
        for attempt in 0..<4 {
            do {
                try governor.restore(all: outcome == "automatic")
                _ = FanChannel.send(FanChannel.finished, to: fd)
                return outcome == "restoration" ? "automatic" : outcome
            } catch { if attempt < 3 { usleep(150_000) } }
        }
        throw FanFailure.restoration
    }
}
