import SwiftUI
import LiteStatsCore

struct FanPlanView: View {
    let service: MonitorService
    @Bindable var session: FanSession
    @State private var readings: [FanReading]?
    @State private var removing = false

    var body: some View {
        let _ = Localization.shared.resolved
        let fans = readings ?? service.snapshot?.thermal.fans ?? []
        let range = FanPlan.fixedRange(for: fans)
        let cpu = service.snapshot?.thermal.cpuTemperature
        let request = FanRequest(plan: session.draft, seconds: session.minutes * 60)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "fanblades").foregroundStyle(.teal)
                Text(session.uncertain ? L("tools.fans") : L("fan." + (session.active?.plan.mode ?? .automatic).rawValue))
                    .fontWeight(.semibold)
                if let plan = session.active?.plan, plan.mode == .boost {
                    Text("+\(Int(plan.boost))%").foregroundStyle(.teal).monospacedDigit()
                }
                if session.remaining > 0 {
                    Text(String(format: "%02d:%02d", session.remaining / 60, session.remaining % 60))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Text(cpu.map { String(format: "CPU  %.1f°C", $0) } ?? "CPU  —").monospacedDigit()
                if session.hasService && session.active == nil && !session.uncertain {
                    Button { removing.toggle() } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 20, height: 20)
                    }.buttonStyle(.plain).help(L("fan.remove")).accessibilityLabel(L("fan.remove"))
                        .disabled(session.busy)
                }
            }
            HStack(spacing: 8) {
                ForEach(fans.prefix(2), id: \.index) { fan in
                    fanCard(fan)
                }
                if fans.isEmpty { Text(L("fan.noFan")).foregroundStyle(.secondary) }
            }
            Group {
                Picker(L("tools.fans"), selection: $session.draft.mode) {
                    ForEach([FanPlan.Mode.boost, .fixed], id: \.self) { mode in Text(L("fan." + mode.rawValue)).tag(mode) }
                }.labelsHidden().pickerStyle(.segmented)
                if !session.uncertain {
                    if session.draft.mode == .boost {
                        slider(L("fan.boostAmount"), $session.draft.boost, 1...100, "%")
                            .help(L("fan.boostHelp"))
                    } else if let range {
                        slider(L("fan.rpm"), $session.draft.fixedRPM, range, " RPM", fixed: true)
                    }
                    HStack {
                        Text(L("fan.duration")).frame(width: 56, alignment: .leading)
                        Picker(L("fan.duration"), selection: $session.minutes) {
                            ForEach(FanRequest.minutes, id: \.self) { minute in
                                Text(minute == 0 ? L("fan.unlimited") : L("uptime.minutes", minute)).tag(minute)
                            }
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                }
            }.disabled(session.busy || session.uncertain || removing)
            Spacer(minLength: 0)
            if removing && !session.uncertain && session.active == nil {
                HStack {
                    Text(L("fan.removeQuestion")).foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    Button(L("history.cancel")) { removing = false }
                    Button(L("fan.remove"), role: .destructive) { removing = false; session.removeService() }
                }.font(.system(size: 11))
            } else {
                actions(request, enabled: FanCompatibility.layout?.matches(fans) == true && cpu != nil && range != nil, progress: progress(fans))
            }
        }
        .font(.system(size: 12)).controlSize(.small)
        .padding(.horizontal, 15).padding(.top, 6).padding(.bottom, 15)
        .frame(width: Theme.panelWidth, height: Theme.bodyHeight, alignment: .topLeading)
        .onChange(of: range, initial: true) { _, range in
            guard let range else { return }
            let snapped = FanPlan.snappedRPM(session.draft.fixedRPM, in: range)
            if snapped != session.draft.fixedRPM { session.draft.fixedRPM = snapped }
        }
        .task(id: session.active) {
            // 收到新目标的写入应答时立即读回，不等上一轮定时刷新。
            let telemetry = FanTelemetry()
            while !Task.isCancelled {
                let fresh = await telemetry.read()
                guard !Task.isCancelled else { return }
                readings = fresh
                try? await Task.sleep(for: .milliseconds(progress(fresh) == nil ? 500 : 200))
            }
        }
    }

    private func fanCard(_ fan: FanReading) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L("fan.index", fan.index + 1))
                Spacer()
                Text(L("fan.target") + " " + (fan.targetRPM.map { String(Int($0.rounded())) } ?? "—"))
            }.font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(fan.rpm.map { String(Int($0.rounded())) } ?? "—").font(.system(size: 18, weight: .medium))
                Text("RPM").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            ProgressView(value: min(1, max(0, (fan.rpm ?? 0) / max(1, fan.maxRPM ?? 1)))).tint(.teal)
        }.monospacedDigit().padding(.horizontal, 11).padding(.vertical, 8)
            .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
    }

    private func progress(_ fans: [FanReading]) -> String? {
        guard session.status == "manual", let plan = session.active?.plan else { return nil }
        if plan.mode == .fixed && fans.contains(where: { abs(($0.targetRPM ?? 0) - plan.fixedRPM) > 80 }) {
            return "fan.status.confirming"
        }
        let adjusting = fans.contains { fan in
            guard let target = fan.targetRPM, let actual = fan.rpm, target > 0 else { return false }
            if plan.mode == .boost && actual == 0 { return false }
            return abs(target - actual) > max(100, target * 0.05)
        }
        return adjusting ? "fan.status.adjusting" : nil
    }

    private func actions(_ request: FanRequest, enabled: Bool, progress: String?) -> some View {
        HStack(spacing: 6) {
            if session.uncertain {
                Text(L("fan.status.restoration")).foregroundStyle(.red)
            } else if !FanCompatibility.supported {
                Text(L("fan.status.unsupported")).foregroundStyle(.secondary)
            } else if !["idle", "manual", "automatic", "stopped"].contains(session.status) {
                Text(L("fan.status." + session.status)).foregroundStyle(.secondary)
            } else if !enabled && session.active == nil {
                Text(L("fan.status.unavailable")).foregroundStyle(.secondary)
            } else if let progress {
                Text(L(progress)).foregroundStyle(.teal)
            }
            Spacer(minLength: 0)
            actionButton(L("fan.restore"), enabled: !session.busy && (session.active != nil || session.uncertain)) {
                session.apply(FanRequest(plan: FanPlan()))
            }
            if !session.uncertain {
                let canApply = FanCompatibility.supported && enabled && !session.busy && request.valid &&
                    (request.seconds != 0 || request != session.active)
                actionButton(L(session.installed ? "fan.apply" : "fan.install"), enabled: canApply) { session.apply(request) }
            }
        }.font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
    }

    private func actionButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.semibold).lineLimit(1).padding(.horizontal, 9)
                .frame(minWidth: 86, minHeight: 25)
                .foregroundStyle(enabled ? Color.black : Color.secondary)
                .background(enabled ? Color.teal : Color.white.opacity(0.1), in: Capsule())
        }.buttonStyle(.plain).disabled(!enabled)
    }

    private func slider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                        _ unit: String, fixed: Bool = false) -> some View {
        let snapped = Binding(get: { value.wrappedValue }, set: {
            value.wrappedValue = fixed ? FanPlan.snappedRPM($0, in: range) : $0.rounded()
        })
        return HStack(spacing: 6) {
            Text(label).frame(width: 56, alignment: .leading)
            Slider(value: snapped, in: range).accessibilityLabel(label)
            Text("\(Int(value.wrappedValue))" + unit).monospacedDigit().frame(width: 68, alignment: .trailing)
            if fixed {
                Stepper(label, value: snapped, in: range, step: FanPlan.fixedStep).labelsHidden()
            }
        }
    }
}
