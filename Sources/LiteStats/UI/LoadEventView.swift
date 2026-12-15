import LiteStatsCore
import SwiftUI

private extension LoadEvent.Signal {
    var label: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: L("panel.memory")
        case .network: L("panel.network")
        case .thermal: L("event.signal.thermal")
        }
    }
    var color: Color {
        switch self {
        case .cpu: .teal
        case .gpu: .indigo
        case .memory: .purple
        case .network: .blue
        case .thermal: .orange
        }
    }
    func format(_ value: Double) -> String {
        switch self {
        case .network: Fmt.rate(value)
        case .thermal: L(value > 0 ? "event.hot" : "event.normal")
        default: Fmt.percent(value)
        }
    }
    func processValue(_ value: Double) -> String {
        switch self {
        case .cpu: L("event.cores", value)
        case .memory: Fmt.bytes(value)
        case .network: Fmt.rate(value)
        default: "—"
        }
    }
}

private func eventClock(_ date: Date) -> String {
    let time = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
    return String(format: "%02d:%02d:%02d", time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
}

private extension LoadEvent {
    var title: String { signals.map(\.label).joined(separator: " + ") }
    var duration: String {
        let total = max(0, Int(end.timeIntervalSince(start).rounded()))
        if total < 60 { return L("history.seconds", total) }
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
    var stateText: String { L("event.status." + status.rawValue) }
    var primary: Signal { signals.first ?? .cpu }
    func peak(_ signal: Signal) -> String {
        peaks[signal]?.value(signal).map { signal.format($0) } ?? "—"
    }
}

struct LoadEventList: View {
    let events: [LoadEvent]
    @State private var selected: LoadEvent?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg").font(.title2)
                    Text(L("event.empty")).font(.headline)
                    Text(L("event.rules")).font(.callout).multilineTextAlignment(.center)
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(events) { event in
                            Button { selected = event } label: {
                                HStack(spacing: 12) {
                                    RoundedRectangle(cornerRadius: 2).fill(event.primary.color).frame(width: 3, height: 31)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(event.title).fontWeight(.medium).lineLimit(1)
                                        Text(HistoryCalendar.dayTitle(event.start) + "  " + eventClock(event.start) + "   ·   " + event.duration)
                                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(event.peak(event.primary)).monospacedDigit().fontWeight(.medium)
                                    Text(event.stateText).frame(width: 85, alignment: .trailing)
                                        .foregroundStyle(event.status == .recording ? Color.orange : Color.secondary)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }.padding(.horizontal, 9).frame(height: 48).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(L("event.open"))
                        }
                    }
                }
                Text(L("event.retention")).font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxHeight: .infinity, alignment: .top)
        .sheet(item: $selected) { event in
            LoadEventDetail(event: events.first { $0.id == event.id } ?? event)
        }
    }
}

struct LoadEventDetail: View {
    let event: LoadEvent
    @Environment(\.dismiss) private var dismiss
    @State private var signal: LoadEvent.Signal
    @State private var hover: Date?

    init(event: LoadEvent) {
        self.event = event
        _signal = State(initialValue: event.primary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(event.title).font(.title3.bold())
                    Text(timeRange + "   ·   " + event.duration + "   ·   " + event.stateText)
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("event.done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 6) {
                ForEach(LoadEvent.Signal.allCases.filter { event.peaks[$0] != nil }, id: \.self) { item in
                    Button { signal = item; hover = nil } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.label).font(.caption).foregroundStyle(.secondary)
                            Text(event.peak(item)).font(.system(size: 14, weight: .semibold)).monospacedDigit()
                        }.lineLimit(1).minimumScaleFactor(0.75).padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(item == signal ? item.color.opacity(0.16) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(item == signal ? item.color : .clear))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            trace
            Divider()
            Text(L("event.processPeaks")).font(.headline)
            VStack(spacing: 10) {
                ForEach([LoadEvent.Signal.cpu, .memory, .network], id: \.self) { item in
                    HStack {
                        Text(item.label).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
                        if let leader = event.leaders[item] {
                            Text(leader.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(item.processValue(leader.value)).fontWeight(.medium).monospacedDigit()
                            Text(eventClock(leader.time)).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                        } else {
                            Spacer()
                            Text(L("event.noSample")).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text(L("event.attribution")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(22).frame(width: 620).background(Color(nsColor: .windowBackgroundColor))
    }

    private var timeRange: String {
        let suffix = Calendar.current.isDate(event.start, inSameDayAs: event.end) ? "" : HistoryCalendar.dayTitle(event.end) + " "
        return HistoryCalendar.dayTitle(event.start) + "  " + eventClock(event.start) + " – " + suffix + eventClock(event.end)
    }

    private var trace: some View {
        // 抽稀后的曲线仍包含选中指标的真实峰值；未上报的 GPU 不补 0。
        var samples = event.points
        if let peak = event.peaks[signal], !samples.contains(where: { $0.time == peak.time }) {
            samples.append(peak)
            samples.sort { $0.time < $1.time }
        }
        let points = samples
        let first = min(event.start, points.first?.time ?? event.start)
        let last = max(event.end, points.last?.time ?? event.end)
        let span = max(1, last.timeIntervalSince(first))
        let current = hover.flatMap { date in points.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) } } ?? event.peaks[signal]
        let top = signal == .network ? max(signal.threshold, points.compactMap { $0.value(signal) }.max() ?? 0) : 1
        return VStack(spacing: 8) {
            HStack {
                Text(L("event.scene")).font(.headline)
                Spacer()
                if let current {
                    Text((hover == nil ? L("event.peak") + "  " : "") + eventClock(current.time) + "  ·  " + (current.value(signal).map { signal.format($0) } ?? "—"))
                        .monospacedDigit().font(.callout)
                }
            }
            GeometryReader { geo in
                Canvas { context, size in
                    func x(_ time: Date) -> CGFloat { size.width * time.timeIntervalSince(first) / span }
                    func y(_ value: Double) -> CGFloat { 4 + (size.height - 8) * (1 - value / top) }
                    let band = CGRect(x: x(event.start), y: 0, width: x(event.end) - x(event.start), height: size.height)
                    context.fill(Path(band), with: .color(signal.color.opacity(0.09)))
                    var rule = Path()
                    rule.move(to: CGPoint(x: 0, y: y(signal.threshold)))
                    rule.addLine(to: CGPoint(x: size.width, y: y(signal.threshold)))
                    context.stroke(rule, with: .color(.secondary.opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    var path = Path()
                    var connected = false
                    for point in points {
                        guard let value = point.value(signal) else { connected = false; continue }
                        let p = CGPoint(x: x(point.time), y: y(value))
                        if connected { path.addLine(to: p) } else { path.move(to: p) }
                        connected = true
                    }
                    context.stroke(path, with: .color(signal.color), lineWidth: 2)
                    if let current, let value = current.value(signal) {
                        context.fill(Path(ellipseIn: CGRect(x: x(current.time) - 3.5, y: y(value) - 3.5, width: 7, height: 7)), with: .color(signal.color))
                    }
                }.onContinuousHover { phase in
                    if case .active(let location) = phase {
                        hover = first.addingTimeInterval(span * location.x / max(1, geo.size.width))
                    } else { hover = nil }
                }
            }.frame(height: 108)
            HStack {
                Text(eventClock(first)); Spacer()
                Text(L("event.threshold", signal.format(signal.threshold))); Spacer()
                Text(eventClock(last))
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
