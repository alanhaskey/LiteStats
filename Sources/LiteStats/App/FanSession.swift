import AppKit
import CryptoKit
import Darwin
import LiteStatsCore
import MachO
import OSLog
import Security

/// 辅助程序的摘要由构建脚本嵌进主程序只读段，不能从同目录的可替换文件获取。
enum FanAuthorization {
    static var digest: String? {
        guard let image = _dyld_get_image_header(0) else { return nil }
        let header = UnsafeRawPointer(image).assumingMemoryBound(to: mach_header_64.self)
        var count: UInt = 0
        guard let ptr = getsectiondata(header, "__TEXT", "__fan_sha256", &count), count == 64 else { return nil }
        let value = String(decoding: UnsafeBufferPointer(start: ptr, count: 64), as: UTF8.self)
        return value.count == 64 && value.allSatisfy(\.isHexDigit) ? value : nil
    }

    static var helper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LiteStatsFanHelper")
    }

    static func matches(_ url: URL, digest: String) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
    }

    static let installedHelper = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/dev.litestats.fans")
    static let job = URL(fileURLWithPath: "/Library/LaunchDaemons/dev.litestats.fans.plist")

    static func codeHash(_ url: URL? = nil) -> String? {
        var code: SecStaticCode?
        if let url {
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess else { return nil }
        } else {
            var current: SecCode?
            guard SecCodeCopySelf([], &current) == errSecSuccess, let current,
                  SecCodeCopyStaticCode(current, [], &code) == errSecSuccess else { return nil }
        }
        var info: CFDictionary?
        guard let code, SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let bytes = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static var installed: Bool {
        guard let hash = digest, let client = codeHash(),
              let bytes = try? Data(contentsOf: job),
              let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              let args = plist["ProgramArguments"] as? [String],
              args == [installedHelper.path, "--service", String(getuid()), client],
              plist["Label"] as? String == FanChannel.service else { return false }
        return matches(installedHelper, digest: hash)
    }

    // 仅首次安装、明确卸载或二进制更新时调用。权限由系统管理，应用不保存口令。

    private static let launcher = #"""
    on run argv
        set cmd to "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c " & quoted form of (item 1 of argv) & " LiteStats"
        repeat with n from 2 to count argv
            set cmd to cmd & " " & quoted form of (item n of argv)
        end repeat
        try
            return do shell script cmd with administrator privileges
        on error errText number errNum
            if errNum is -128 then return "cancelled"
            return "authorization"
        end try
    end run
    """#

    private static let script = #"""
    set -eu
    umask 077
    label=dev.litestats.fans
    bin=/Library/PrivilegedHelperTools/$label
    plist=/Library/LaunchDaemons/$label.plist
    if [ "$5" = remove ]; then
        if /bin/launchctl print system/$label >/dev/null 2>&1; then /bin/launchctl bootout system/$label; fi
        /bin/rm -f "$plist" "$bin"
        echo removed
        exit 0
    fi
    dir=$(/usr/bin/mktemp -d /private/var/run/litestats.XXXXXXXX)
    trap '/bin/rm -f "$dir/helper" "$dir/job"; /bin/rmdir "$dir"' EXIT
    /bin/cat "$1" > "$dir/helper"
    actual=$(/usr/bin/shasum -a 256 < "$dir/helper")
    [ "${actual%% *}" = "$2" ] || { echo integrity; exit 0; }
    /usr/bin/codesign --verify --strict "$dir/helper"
    case "$3" in ''|*[!0-9]*) exit 1 ;; esac
    case "$4" in ''|*[!0-9a-f]*) exit 1 ;; esac
    [ "${#4}" = 40 ] && [ "$3" -gt 0 ] || exit 1
    /bin/cat > "$dir/job" <<EOF
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array><string>$bin</string><string>--service</string><string>$3</string><string>$4</string></array>
    <key>MachServices</key><dict><key>$label</key><true/></dict>
    <key>AssociatedBundleIdentifiers</key><array><string>dev.litestats.app</string></array>
    </dict></plist>
    EOF
    /usr/bin/plutil -lint "$dir/job" >/dev/null
    if /bin/launchctl print system/$label >/dev/null 2>&1; then /bin/launchctl bootout system/$label; fi
    [ -d /Library/PrivilegedHelperTools ] || /usr/bin/install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
    /usr/bin/install -o root -g wheel -m 755 "$dir/helper" "$bin"
    /usr/bin/install -o root -g wheel -m 644 "$dir/job" "$plist"
    /bin/launchctl bootstrap system "$plist" || { /bin/rm -f "$plist" "$bin"; exit 1; }
    echo installed
    """#

    static func configure(remove: Bool) -> String {
        guard let hash = digest, let client = codeHash(), remove || matches(helper, digest: hash) else { return "integrity" }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", launcher, "--", script, helper.path, hash, String(getuid()), client, remove ? "remove" : "install"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "authorization" }
        let response = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: response, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 草稿和控制连接由各屏共用，切页、收起都不改变生效的散热模式。
@MainActor @Observable
final class FanSession {
    var onRestoreFailure: (() -> Void)?
    private let defaults: UserDefaults
    var draft: FanPlan {
        didSet { defaults.set(try? JSONEncoder().encode(draft), forKey: "tools.fanDraft") }
    }
    var minutes = 0

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var saved = defaults.data(forKey: "tools.fanDraft").flatMap { try? JSONDecoder().decode(FanPlan.self, from: $0) } ?? FanPlan()
        saved.fixedRPM = FanPlan.snappedRPM(saved.fixedRPM, in: 100...30000)
        if !saved.valid { saved = FanPlan() }
        if saved.mode == .automatic { saved.mode = .boost }
        draft = saved
    }

    private(set) var installed = FanAuthorization.installed
    private(set) var status = "idle"
    private(set) var active: FanRequest?
    private(set) var remaining = 0
    private(set) var uncertain = false
    private(set) var pending: FanRequest?
    private var connection: NSXPCConnection?
    private var channel: Int32 = -1
    private var timer: Timer?
    private var deadline: ContinuousClock.Instant?
    private var lastReply = ContinuousClock.now
    private var sentAt = ContinuousClock.now
    private static let log = Logger(subsystem: "dev.litestats.app", category: "FanControl")
    private var reader: DispatchSourceRead?
    private var ready = false
    private var releasedAt: ContinuousClock.Instant?
    private var generation = 0
    private var started = false
    private var queued: FanRequest?
    private var wakePolicy = FanWakePolicy()
    var busy: Bool { pending != nil || status == "stopping" || status == "authorizing" }
    private(set) var hasService = FileManager.default.fileExists(atPath: FanAuthorization.job.path)

    func apply(_ request: FanRequest) {
        guard !wakePolicy.sleeping, !busy, request.valid, !uncertain || request.plan.mode == .automatic else { return }
        if request == active && request.seconds == 0 { return }
        guard FanCompatibility.supported else { status = "unsupported"; return }
        guard installed else {
            configure(remove: false, request: request)
            return
        }
        if let active, channel >= 0, let adjustment = FanChannel.adjustment(from: active, to: request) {
            // 不先退出手动模式，避免系统在两次固定转速之间先把风扇降到零。
            sentAt = .now
            guard FanChannel.send(adjustment, to: channel) else { disconnect(); return }
            pending = request
            status = "checking"
            timer?.fireDate = Date(timeIntervalSinceNow: 1)
            return
        }
        if connection != nil {
            // 必须等旧策略确认释放，不能两个控制回路同时写入。
            queued = request.plan.mode == .automatic ? nil : request
            disconnect()
        } else { begin(request) }
    }

    func removeService() {
        guard !busy, active == nil, connection == nil, !uncertain else { return }
        configure(remove: true, request: nil)
    }

    private func configure(remove: Bool, request: FanRequest?) {
        status = "authorizing"
        pending = request
        Task { [self] in
            let result = await Task.detached(priority: .userInitiated) {
                // 先用普通用户权限检查读数；不对缺键、布局不符的机器索取安装权限。
                if !remove, request?.plan.mode != .automatic {
                    do {
                        let sample = try FanHardwareReader().probe()
                        guard sample.modes.allSatisfy({ $0 == 0 }) else { return "occupied" }
                    } catch FanFailure.unsupported { return "unsupported" }
                    catch { return "unavailable" }
                }
                return FanAuthorization.configure(remove: remove)
            }.value
            installed = FanAuthorization.installed
            hasService = FileManager.default.fileExists(atPath: FanAuthorization.job.path)
            let next = pending
            pending = nil
            switch result {
            case "installed" where installed:
                status = "idle"
                if let next { begin(next) }
            case "removed": status = "idle"
            case "cancelled", "integrity", "unsupported", "occupied", "unavailable": status = result
            default: status = "authorization"
            }
        }
    }

    private func begin(_ request: FanRequest) {
        sentAt = .now
        guard let hash = FanAuthorization.digest, FanAuthorization.matches(FanAuthorization.helper, digest: hash),
              let serverHash = FanAuthorization.codeHash(FanAuthorization.helper),
              let data = try? JSONEncoder().encode(request) else { status = "integrity"; return }
        guard let pair = try? FanChannel.pair() else { status = "invalid"; return }
        channel = pair.app
        pending = request
        started = false
        generation += 1
        let id = generation
        lastReply = .now
        status = "checking"
        let xpc = NSXPCConnection(machServiceName: FanChannel.service, options: .privileged)
        xpc.setCodeSigningRequirement("cdhash H\"\(serverHash)\"")
        xpc.remoteObjectInterface = NSXPCInterface(with: FanService.self)
        connection = xpc
        let failure: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.finish("authorization", id: id) }
        }
        xpc.invalidationHandler = failure
        xpc.interruptionHandler = failure
        xpc.resume()
        guard let service = xpc.remoteObjectProxyWithErrorHandler({ _ in failure() }) as? FanService else {
            finish("authorization", id: id); return
        }
        // 握手和状态按可读事件即时处理；计时器只负责心跳和超时，不轮询应答。
        let fd = pair.app
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.generation == id, self.channel == fd else { return }
            self.receive()
        }
        source.setCancelHandler { close(fd) }
        reader = source
        source.resume()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == id else { return }
                self.heartbeat()
            }
        }
        timer.tolerance = 0.05
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        service.start(data, channel: pair.helper) { [weak self] result in
            Task { @MainActor in self?.finish(result, id: id) }
        }
    }

    private func receive() {
        do {
            while let value = try FanChannel.read(channel) {
                lastReply = .now
                switch value {
                case FanChannel.ready:
                    guard !ready, let pending else { disconnect(); return }
                    ready = true
                    deadline = pending.deadline(from: lastReply)
                    timer?.fireDate = Date(timeIntervalSinceNow: 1)
                    // 刚从手动切回时，目标寄存器可能仍是上一份计划；留一个系统采样周期。
                    if pending.plan.mode == .boost, let releasedAt, lastReply - releasedAt < .seconds(1) { continue }
                    heartbeat()
                    if channel < 0 { return }
                case FanChannel.manual, FanChannel.waiting, FanChannel.cooling,
                     FanChannel.updatedManual, FanChannel.updatedWaiting, FanChannel.updatedCooling:
                    guard started else { disconnect(); return }
                    let updated = value == FanChannel.updatedManual || value == FanChannel.updatedWaiting || value == FanChannel.updatedCooling
                    if let pending {
                        if active != nil && !updated { continue }
                        let elapsed = (lastReply - sentAt).components
                        let millis = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                        Self.log.notice("Fan reply mode=\(pending.plan.mode.rawValue, privacy: .public) status=\(value) elapsed=\(millis)ms")
                        active = pending
                        self.pending = nil
                    }
                    switch value {
                    case FanChannel.manual, FanChannel.updatedManual: status = "manual"
                    case FanChannel.cooling, FanChannel.updatedCooling: status = "cooling"
                    default: status = "waiting"
                    }
                case FanChannel.finished: disconnect(); return
                default: disconnect(); return
                }
            }
        } catch { disconnect() }
    }

    private func heartbeat() {
        guard !wakePolicy.sleeping else { return }
        let now = ContinuousClock.now
        if now - lastReply > .seconds(5) { finish("authorization", id: generation); return }
        guard channel >= 0, ready else { return }
        if let deadline {
            remaining = max(0, Int((deadline - now).components.seconds))
            if now >= deadline { disconnect(); return }
        }
        guard FanChannel.send(FanChannel.pulse, to: channel) else { disconnect(); return }
        started = true
    }

    private func finish(_ result: String, id: Int) {
        guard id == generation, connection != nil else { return }
        let next = queued
        queued = nil
        disconnect()
        connection?.invalidate(); connection = nil
        timer?.invalidate(); timer = nil
        if started { releasedAt = .now }
        active = nil; pending = nil
        deadline = nil; ready = false; remaining = 0
        let known = ["unsupported", "occupied", "sensor", "overheat", "invalid", "write", "modeLost", "targetRejected", "stalled", "rampTimeout", "restoration", "stopped", "automatic"]
        status = known.contains(result) ? result : "authorization"
        if result == "automatic" { uncertain = false }
        if result == "restoration" || (started && (status == "authorization" || status == "invalid")) { uncertain = true }
        started = false
        wakePolicy.didRelease(success: result == "stopped" && !uncertain)
        if uncertain { status = "restoration"; onRestoreFailure?(); return }
        if let request = wakePolicy.take() { resume(request); return }
        if result == "stopped", let next { begin(next); return }
        if ["stopped", "automatic", "sensor", "overheat", "modeLost", "targetRejected", "stalled", "rampTimeout", "write"].contains(status) {
            minutes = 0
        }
    }

    /// 只记住已确认的不限时会话，不把未应用的草稿、到期计划或故障状态带到唤醒后。
    func suspend() {
        guard !wakePolicy.sleeping else { return }
        wakePolicy.suspend(active: busy || uncertain ? nil : active)
        queued = nil
        pending = nil
        if connection != nil { disconnect() }
    }

    func wake() {
        guard wakePolicy.sleeping else { return }
        wakePolicy.wake()
        // 唤醒时旧连接的停止应答可能还在主队列中，不把睡眠时长计入应答超时。
        if connection != nil { lastReply = .now }
        if let request = wakePolicy.take() { resume(request) }
    }

    private func resume(_ request: FanRequest) {
        guard connection == nil, !uncertain, FanCompatibility.supported, FanAuthorization.installed else {
            installed = false
            status = "authorization"
            return
        }
        // 重新获取系统目标并做完整热检查，不调用交互式安装，也不重试故障。
        begin(request)
    }

    func stop() {
        wakePolicy.didRelease(success: false)
        queued = nil
        pending = nil
        if connection != nil { disconnect() }
    }

    private func disconnect() {
        status = "stopping"
        if channel >= 0 {
            shutdown(channel, SHUT_RDWR)
            reader?.cancel() // FD 由取消回调关闭，避免旧事件读到新会话的 FD。
            reader = nil
            channel = -1
        }
    }
}
