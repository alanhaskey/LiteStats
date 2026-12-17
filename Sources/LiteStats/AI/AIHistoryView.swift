import LiteStatsCore
import SwiftUI

private func tokenText(_ number: Int64) -> String {
    for (unit, label) in [(1_000_000_000, "B"), (1_000_000, "M"), (1_000, "K")] where number >= unit {
        return String(format: "%.2f", Double(number) / Double(unit)) + label
    }
    return String(number)
}

private extension AIQuantity {
    var tokenLabel: String { count == 0 ? "—" : tokenText(tokens) }
    func line(_ account: AIAccount) -> String { tokenLabel + " tokens   " + account.money(estimate, estimate: true) }
}

struct AIMonitorRow: View {
    let account: AIAccount
    var monitor = AIMonitor.shared
    @State private var hover = false
    var body: some View {
        let summary = monitor.summaries[account.id] ?? AISummary()
        let stale = summary.warning != nil || monitor.errorNote != nil
        let middle = account.money(summary.panelSpend)
        Button { monitor.openHistory?(account.id) } label: {
            HStack(spacing: 5) {
                AIToolIcon(tool: account.tool, size: 16)
                Text(account.name).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
                Text(summary.today.tokenLabel + " tok").foregroundStyle(Theme.label).frame(width: 79, alignment: .trailing)
                Text(middle).frame(width: 71, alignment: .trailing)
                if monitor.visible.contains(where: \.checkBalance) {
                    Text(account.checkBalance ? aiText("余 ", "Bal ") + account.money(summary.balance?.amount) : "—")
                        .foregroundStyle(stale ? Color.orange : Theme.value).frame(width: 93, alignment: .trailing)
                }
                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(hover ? Theme.value : Theme.subtle)
            }.lineLimit(1).minimumScaleFactor(0.8).font(.system(size: 11)).monospacedDigit()
                .frame(height: Theme.aiRowHeight).background(hover ? Color.white.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }.help(tooltip(summary))
    }
    private func tooltip(_ data: AISummary) -> String {
        var lines = [account.name + "  ·  " + account.tool.label,
                     aiText("今日  ", "Today  ") + data.today.line(account),
                     aiText("昨天同期  ", "Yesterday to now  ") + data.yesterday.line(account),
                     aiText("过去 1 小时  ", "Last hour  ") + data.hour.line(account)]
        if data.today.estimate == nil, let spend = data.sampledSpend {
            lines.append(aiText("余额下降累计（估算）  ", "Observed decreases (estimate)  ") + account.money(spend))
        }
        if let balance = data.balance { lines.append(aiText("余额更新于 ", "Balance as of ") + balance.date.formatted(date: .abbreviated, time: .shortened)) }
        if let warning = data.warning ?? monitor.errorNote { lines.append(warning) }
        return lines.joined(separator: "\n")
    }
}

struct AIHistoryView: View {
    let range: DateInterval
    let initialAccountID: UUID?
    let selection: HistorySelection
    var monitor = AIMonitor.shared
    @State private var selectedID: UUID?
    @State private var data: AIHistoryData?
    @State private var failed = false
    @State private var recent = false
    @State private var cost = false
    @State private var focus: DateInterval?
    private struct Request: Equatable {
        let account: AIAccount?
        let range: DateInterval
        let selection: HistorySelection
        let recent: Bool
        let revision: Int
        let focus: DateInterval?
    }
    private var selected: AIAccount? {
        monitor.accounts.first { $0.id == (selectedID ?? initialAccountID) } ?? monitor.accounts.first
    }
    var body: some View {
        let request = Request(account: selected, range: range, selection: selection, recent: recent, revision: monitor.revision, focus: focus)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let account = selected {
                    controls(account)
                    if let warning = monitor.errorNote ?? monitor.summaries[account.id]?.warning {
                        Text(warning).foregroundStyle(.orange).font(.callout)
                    }
                    if let data {
                        summary(data, account)
                        if data.current.total.count > 0 {
                            AITrend(report: data.current, account: account, cost: $cost) { interval in
                                if interval.duration >= 3600 && interval != data.current.range { focus = interval }
                            }
                            breakdown(data.current, account)
                        } else {
                            Text(aiText("此时段没有可读取的本机用量记录。", "No readable local usage for this period.")).foregroundStyle(.secondary)
                        }
                    } else if failed { Text(aiText("读取 AI 历史失败。", "Could not read AI history.")) }
                    else { ProgressView() }
                } else {
                    ContentUnavailableView(aiText("尚未添加 AI 工具", "No AI tools yet"), systemImage: "sparkles", description: Text(aiText("在设置 → AI 监控中添加 Codex 或 DSH NEXT。", "Add Codex or DSH NEXT in Settings → AI monitoring."))).frame(height: 310)
                }
            }.padding(.horizontal, 22).padding(.vertical, 16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: selection) { recent = false; focus = nil }
        .onChange(of: selected?.id) { focus = nil; data = nil }
        .task(id: request) {
            guard let account = request.account else { data = nil; return }
            failed = false
            let now = Date()
            let current = request.focus ?? (request.recent ? DateInterval(start: now.addingTimeInterval(-3600), end: now) : request.range)
            let unit: Calendar.Component = request.focus != nil ? .day : (selection == .thisMonth ? .month : (selection == .thisYear ? .year : .day))
            let previous = AIReport.previous(current, now: now, period: unit)
            do {
                let next = try await monitor.collector.history(account, range: current, previous: previous)
                guard !Task.isCancelled else { return }
                data = next
            } catch { if !Task.isCancelled { data = nil; failed = true } }
        }
    }
    private func controls(_ account: AIAccount) -> some View {
        HStack {
            AIToolIcon(tool: account.tool, size: 20)
            Picker("", selection: Binding(get: { account.id }, set: { selectedID = $0 })) {
                ForEach(monitor.accounts) { item in Text(item.name).tag(item.id) }
            }.labelsHidden().frame(maxWidth: 185)
            if !monitor.enabled { Text(aiText("已暂停", "Paused")).foregroundStyle(.secondary) }
            Spacer()
            if focus != nil { Button(aiText("返回所选范围", "Back to range")) { focus = nil } }
            else {
                Picker("", selection: $recent) {
                    Text(aiText("所选日期", "Selected dates")).tag(false)
                    Text(aiText("过去 1 小时", "Last hour")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 204)
            }
            Button(action: monitor.refresh) { Image(systemName: "arrow.clockwise") }
                .disabled(monitor.refreshing || !monitor.enabled).help(aiText("重新采集本机用量和余额", "Refresh usage and balance"))
        }
    }
    private func compareTitle(_ report: AIReport) -> String {
        if report.range.duration <= 3600 { return aiText("前一小时", "Previous hour") }
        if focus == nil {
            switch selection {
            case .today: return aiText("昨天同期", "Yesterday")
            case .thisMonth: return aiText("上月同期", "Last month")
            case .thisYear: return aiText("去年同期", "Last year")
            default: break
            }
        }
        return aiText("上期同期", "Prior period")
    }
    private func change(_ amount: Decimal?, _ prior: Decimal?) -> String {
        guard let amount, let prior, prior > 0 else { return "" }
        let percent = NSDecimalNumber(decimal: (amount - prior) * 100 / prior).doubleValue
        return String(format: "  %+.1f%%", percent)
    }
    private func summary(_ data: AIHistoryData, _ account: AIAccount) -> some View {
        let current = data.current.total, prior = data.previous.total
        let balance = monitor.enabled ? monitor.summaries[account.id]?.balance : nil
        let comparison = compareTitle(data.current)
        let tokenDelta = current.count == 0 ? "" : change(Decimal(current.tokens), Decimal(prior.tokens))
        let sampled = data.sampledSpend != nil
        let price = current.estimate ?? data.sampledSpend
        let priorPrice = sampled ? data.previousSampledSpend : prior.estimate
        let priceDelta = change(price, priorPrice)
        let priceTitle = sampled ? aiText("余额下降累计", "Observed decreases") : aiText("估算费用", "Est. cost")
        let balanceTitle = account.tool == .dsh ? aiText("充值余额", "Paid balance") : aiText("账户余额", "Balance")
        return VStack(alignment: .leading, spacing: 8) {
            if focus != nil || recent {
                Text(data.current.range.start.formatted(date: .abbreviated, time: .shortened) + " – " + data.current.range.end.formatted(date: .abbreviated, time: .shortened)).font(.callout)
            }
            HStack(spacing: 10) {
                card("Tokens", current.tokenLabel, comparison + "  " + prior.tokenLabel + tokenDelta, .teal)
                card(priceTitle, account.money(price), comparison + "  " + account.money(priorPrice) + priceDelta, .purple)
                    .help(sampled ? aiText("按相邻余额采样估算，可能含其他设备消费。", "From sampled decreases, including other devices.") : aiText("按本机用量和模型单价估算。", "Based on local usage and model rates."))
                card(balanceTitle, account.money(balance?.amount), balance?.date.formatted(date: .abbreviated, time: .shortened) ?? "—", .blue)
            }
        }
    }
    private func card(_ label: String, _ value: String, _ note: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.system(size: 23, weight: .semibold)).foregroundStyle(color)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }.lineLimit(1).minimumScaleFactor(0.78).monospacedDigit().padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
    }
    private func breakdown(_ report: AIReport, _ account: AIAccount) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(aiText("模型", "Model")).frame(maxWidth: .infinity, alignment: .leading)
                Text(aiText("非缓存输入", "New input")).frame(width: 86, alignment: .trailing)
                Text(aiText("缓存", "Cached")).frame(width: 74, alignment: .trailing)
                Text(aiText("输出", "Output")).frame(width: 74, alignment: .trailing)
                Text(aiText("估算费用", "Est. cost")).frame(width: 90, alignment: .trailing)
            }.foregroundStyle(.secondary)
            Divider()
            ForEach(report.models.keys.sorted { report.models[$0]!.tokens > report.models[$1]!.tokens }, id: \.self) { label in
                if let value = report.models[label] {
                    HStack {
                        Text(label).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).help(label)
                        Text(tokenText(value.input)).frame(width: 86, alignment: .trailing)
                        Text(tokenText(value.cached)).frame(width: 74, alignment: .trailing)
                        Text(tokenText(value.output)).frame(width: 74, alignment: .trailing)
                        Text(account.money(value.estimate, estimate: true)).frame(width: 90, alignment: .trailing)
                    }.help("\(value.input) + \(value.cached) + \(value.output) = \(value.tokens) tokens")
                }
            }
        }.font(.callout).lineLimit(1).minimumScaleFactor(0.75).monospacedDigit().padding(15)
            .background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct AITrend: View {
    let report: AIReport
    let account: AIAccount
    @Binding var cost: Bool
    let select: (DateInterval) -> Void
    @State private var hovered: Date?
    private func value(_ date: Date) -> Double? {
        guard let q = report.trend[date] else { return nil }
        if !cost { return Double(q.tokens) }
        return q.estimate.map { NSDecimalNumber(decimal: $0).doubleValue }
    }
    private func label(_ date: Date) -> String {
        let c = Calendar.current
        switch report.grain {
        case .fiveMinutes, .hour: return String(format: "%02d:%02d", c.component(.hour, from: date), c.component(.minute, from: date))
        case .day, .week: return "\(c.component(.month, from: date))/\(c.component(.day, from: date))"
        case .month: return "\(c.component(.year, from: date))/\(c.component(.month, from: date))"
        case .year: return String(c.component(.year, from: date))
        }
    }
    var body: some View {
        let dates = report.boundaries
        let peak = max(0.00000001, dates.compactMap(value).max() ?? 0)
        let active = hovered ?? dates.max { (value($0) ?? -1) < (value($1) ?? -1) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("", selection: $cost) { Text("Tokens").tag(false); Text(aiText("估算费用", "Est. cost")).tag(true) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 165)
                Spacer()
                if let date = active {
                    Text(label(date) + "   " + (report.trend[date]?.line(account) ?? "—")).font(.caption).monospacedDigit()
                }
            }
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(dates.enumerated()), id: \.element) { index, date in
                    let height = (value(date) ?? 0) / peak
                    RoundedRectangle(cornerRadius: 3).fill(cost ? Color.purple : Color.teal)
                        .opacity(hovered == nil || hovered == date ? 0.9 : 0.42)
                        .frame(height: max(2, 102 * height)).opacity(value(date) == nil ? 0.12 : 1)
                        .frame(maxWidth: .infinity, minHeight: 105, alignment: .bottom).contentShape(Rectangle())
                        .onHover { if $0 { hovered = date } else if hovered == date { hovered = nil } }
                        .onTapGesture {
                            let end = index + 1 < dates.count ? dates[index+1] : report.range.end
                            select(DateInterval(start: date, end: end))
                        }
                }
            }
            HStack {
                if let first = dates.first { Text(label(first)) }
                Spacer()
                if dates.count > 3 { Text(label(dates[dates.count / 2])) }
                Spacer()
                if let last = dates.last { Text(label(last)) }
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(15).background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12))
    }
}
