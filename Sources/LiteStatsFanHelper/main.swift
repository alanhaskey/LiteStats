import Darwin
import Foundation
import LiteStatsCore

/// 每个连接只运行一份策略。授权服务空闲后退出，下一次由 launchd 按需启动。
private final class Service: NSObject, FanService, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var active: Int32 = -1
    private var terminating = false
    private var lastActivity = ContinuousClock.now
    private let user: uid_t

    init(user: uid_t) { self.user = user }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == user else { return false }
        connection.exportedInterface = NSXPCInterface(with: FanService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func start(_ data: Data, channel: FileHandle, reply: @escaping (String) -> Void) {
        let fd = channel.fileDescriptor
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout.size(ofValue: address))
        let isLocal = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) == 0 }
        }
        guard data.count <= 2048, let request = try? JSONDecoder().decode(FanRequest.self, from: data),
              request.valid, isLocal, address.ss_family == AF_UNIX, FanChannel.configure(fd) else {
            reply("invalid"); return
        }
        guard lock.withLock({
            guard active == -1, !terminating else { return false }
            active = fd
            return true
        }) else { reply("occupied"); return }
        let result: String
        do {
            result = try FanLease.run(request: request, driver: Hardware(), fd: fd)
        } catch let error as FanFailure { result = String(describing: error) }
        catch { result = "invalid" }
        let shouldExit = lock.withLock {
            active = -1
            lastActivity = .now
            return terminating
        }
        try? channel.close()
        reply(result)
        if shouldExit { exit(0) }
    }

    func interrupt() {
        lock.withLock {
            terminating = true
            guard active >= 0 else { exit(0) }
            shutdown(active, SHUT_RDWR)
        }
    }
    func exitWhenIdle() {
        lock.withLock {
            if active < 0, ContinuousClock.now - lastActivity > .seconds(20) { exit(0) }
        }
    }
}

private func serve() -> Never {
    let args = CommandLine.arguments
    guard geteuid() == 0, args.count == 4, args[1] == "--service",
          let uid = uid_t(args[2]), uid > 0, args[3].count == 40, args[3].allSatisfy(\.isHexDigit) else { exit(64) }
    let service = Service(user: uid)
    let listener = NSXPCListener(machServiceName: FanChannel.service)
    listener.setConnectionCodeSigningRequirement("cdhash H\"\(args[3])\"")
    listener.delegate = service
    listener.resume()
    let signals = [SIGTERM, SIGINT, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { service.interrupt() }
        source.resume()
        return source
    }
    let idle = DispatchSource.makeTimerSource(queue: .global())
    idle.schedule(deadline: .now() + 25, repeating: 10)
    idle.setEventHandler { service.exitWhenIdle() }
    idle.resume()
    withExtendedLifetime((listener, signals, idle, service)) { dispatchMain() }
}

if CommandLine.arguments.dropFirst() == ["--probe"] {
    print("Read-only: model=\(FanCompatibility.model)")
    do {
        let reader = try FanHardwareReader()
        let sample = try reader.probe()
        print("fans=\(sample.fans.count) modes=\(sample.modes) limits=\(reader.limits) fresh-temperature=true")
    } catch {
        print(error, FanHardwareReader.diagnostics())
        exit(1)
    }
} else { serve() }
