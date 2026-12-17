import SwiftUI
import LiteStatsCore

struct AISettingsView: View {
    var monitor = AIMonitor.shared
    @State private var editing: AIAccount?
    @State private var deleting: AIAccount?
    var body: some View {
        PreferenceCard(aiText("监控", "Monitoring")) {
            PreferenceRow(aiText("启用 AI 监控", "Enable AI monitoring")) {
                Toggle("", isOn: Binding(get: { monitor.enabled }, set: monitor.setEnabled)).labelsHidden()
            }
            .help(aiText("从本机会话日志统计 Token，不保存对话。", "Reads token counts from local sessions. No chats are stored."))
            if monitor.enabled {
                Divider()
                PreferenceRow(aiText("API 余额刷新", "API balance refresh")) {
                    Picker("", selection: Binding(get: { monitor.balanceInterval }, set: monitor.setInterval)) {
                        Text(aiText("30 秒", "30 sec")).tag(30)
                        Text(aiText("1 分钟", "1 min")).tag(60)
                        Text(aiText("5 分钟", "5 min")).tag(300)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 220)
                }
            }
        }
        if monitor.enabled || !monitor.accounts.isEmpty {
            PreferenceCard(aiText("账户", "Accounts")) {
                ForEach(monitor.accounts) { account in
                    accountRow(account)
                    Divider()
                }
                HStack {
                    ForEach(AITool.allCases.filter { tool in !monitor.accounts.contains(where: { $0.tool == tool }) }, id: \.self) { tool in
                        Button { editing = AIAccount(tool: tool) } label: { Label(tool.label, systemImage: "plus") }.disabled(!monitor.enabled)
                    }
                    if monitor.accounts.count == 2 {
                        Button(action: monitor.reverseOrder) { Label(aiText("交换顺序", "Swap rows"), systemImage: "arrow.up.arrow.down") }
                    }
                    Spacer()
                    if monitor.refreshing { ProgressView().controlSize(.small) }
                    Button(aiText("立即刷新", "Refresh now"), action: monitor.refresh)
                        .disabled(!monitor.enabled || monitor.accounts.isEmpty || monitor.refreshing)
                }
                if let note = monitor.errorNote { Text(note).foregroundStyle(.orange) }
            }
        }
        Color.clear.frame(height: 0)
            .sheet(item: $editing) { AIAccountEditor(initial: $0) }
            .alert(aiText("移除账户？", "Remove account?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { account in
                Button(aiText("移除", "Remove"), role: .destructive) { Task { await monitor.remove(account) } }
                Button(L("history.cancel"), role: .cancel) {}
            } message: { _ in Text(aiText("删除 LiteStats 保存的密钥、用量和余额记录。原始日志不受影响，重新添加时会重新导入。", "Deletes this tool’s LiteStats key, usage and balances. Original logs remain available for reimport.")) }
    }
    private func accountRow(_ account: AIAccount) -> some View {
        let summary = monitor.summaries[account.id]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                AIToolIcon(tool: account.tool, size: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.name).fontWeight(.medium).lineLimit(1)
                    Text(account.checkBalance ? aiText("余额 ", "Balance ") + account.money(summary?.balance?.amount) : aiText("仅统计用量", "Usage only")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(aiText("显示", "Show"), isOn: Binding(get: { account.visible }, set: { _ in monitor.toggle(account.id) })).fixedSize().controlSize(.small)
                Button(aiText("编辑", "Edit")) { editing = account }
                Button { deleting = account } label: { Image(systemName: "trash") }.accessibilityLabel(aiText("移除", "Remove"))
            }
            if let warning = summary?.warning { Text(warning).font(.caption).foregroundStyle(.orange) }
        }
    }
}

private struct RateRow: Identifiable {
    let id = UUID()
    var model = "", input = "", cached = "", output = ""
    var price: AIPrice? {
        func parse(_ text: String) -> Decimal? {
            guard text.wholeMatch(of: /[0-9]{1,9}(\.[0-9]{1,10})?/) != nil else { return nil }
            return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        }
        guard let i = parse(input), let c = parse(cached), let o = parse(output) else { return nil }
        return AIPrice(input: i, cached: c, output: o)
    }
}

struct AIAccountEditor: View {
    let initial: AIAccount
    @State private var account: AIAccount
    @State private var key = ""
    @State private var rates: [RateRow]
    @State private var note = ""
    @State private var testing = false
    @Environment(\.dismiss) private var dismiss
    init(initial: AIAccount) {
        self.initial = initial
        var draft = initial
        if initial.tool == .dsh && !initial.checkBalance { draft.useOfficialAPI = true }
        _account = State(initialValue: draft)
        _rates = State(initialValue: initial.rates.sorted { $0.key < $1.key }.map {
            RateRow(model: $0.key, input: "\($0.value.input)", cached: "\($0.value.cached)", output: "\($0.value.output)")
        })
    }
    private var relay: Bool { account.tool == .codex }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { AIToolIcon(tool: account.tool, size: 24); Text(account.tool.label).font(.title2.bold()) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TextField(aiText("显示名称", "Name"), text: $account.name)
                        Picker(aiText("币种", "Currency"), selection: $account.currency) {
                            Text("USD").tag("USD"); Text("CNY").tag("CNY")
                        }.frame(width: 135)
                    }
                    Toggle(aiText("在监控面板显示", "Show in monitor"), isOn: $account.visible)
                    Divider()
                    Toggle(relay ? aiText("查询中转站余额", "Relay balance") : aiText("查询充值余额", "Paid balance"), isOn: $account.checkBalance)
                    if account.checkBalance {
                        if !relay {
                            Picker(aiText("来源", "Source"), selection: Binding(get: { !account.usesPlugin }, set: { account.useOfficialAPI = $0 })) {
                                Text(aiText("官方 API Key", "Official API key")).tag(true)
                                Text(aiText("DSH 插件", "DSH plugin")).tag(false)
                            }.pickerStyle(.segmented)
                        }
                        if account.usesPlugin {
                            if let url = Bundle.main.url(forResource: "dsh-balance", withExtension: nil) {
                                Button(aiText("查看插件与安装说明", "Show plugin and instructions")) { NSWorkspace.shared.open(url) }
                            }
                        } else {
                            if relay {
                                TextField(aiText("HTTPS 基础地址", "HTTPS base URL"), text: $account.base, prompt: Text("https://example.com"))
                            }
                            let saved = initial.checkBalance && !initial.usesPlugin && initial.keyEndpoint == account.keyEndpoint
                            SecureField(saved ? aiText("API Key · 留空保留", "Leave blank to keep key") : (relay ? "API Key" : aiText("同一账号的 DeepSeek API Key", "DeepSeek API key for the same account")), text: $key)
                                .help(aiText("仅保存在系统钥匙串", "Stored in Keychain only"))
                            Text((try? AIBalance.endpoint(account.keyEndpoint).absoluteString) ?? "{baseUrl}/user/balance")
                                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
                        }
                        Button(aiText("测试连接", "Test connection")) { test() }
                    }
                    Divider()
                    Text(aiText("估算单价 · 每百万 Token", "Estimated price per million tokens") + " (\(account.currency))").font(.headline)
                        .help(aiText("* 为默认价，修改后重算历史。", "Use * as fallback. Edits reprice historical usage."))
                    if !relay && account.currency == "CNY" && rates.isEmpty {
                        Text(aiText("使用内置参考价", "Using built-in rates")).foregroundStyle(.secondary)
                    }
                    ForEach($rates) { $rate in
                        HStack {
                            TextField(aiText("模型", "Model"), text: $rate.model)
                            TextField(aiText("输入", "Input"), text: $rate.input).frame(width: 66)
                            TextField(aiText("缓存", "Cached"), text: $rate.cached).frame(width: 66)
                            TextField(aiText("输出", "Output"), text: $rate.output).frame(width: 66)
                            Button { rates.removeAll { $0.id == rate.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                        }
                    }
                    Button(aiText("＋ 添加模型价格", "+ Add model rate")) { rates.append(RateRow()) }
                }.font(.callout).textFieldStyle(.roundedBorder).padding(2).disabled(testing)
            }
            if !note.isEmpty { Text(note).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(L("history.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(aiText("保存", "Save")) { save() }.keyboardShortcut(.defaultAction).disabled(testing)
            }
        }.padding(22).frame(width: 500, height: 475)
            .onChange(of: account) { note = "" }.onChange(of: key) { note = "" }
    }
    private func test() {
        testing = true; note = "…"
        Task {
            defer { testing = false }
            do {
                let value = try await AIRelay.fetch(account, key: key)
                note = aiText("余额：", "Balance: ") + account.money(value.amount)
            } catch { note = AIRelay.message(error) }
        }
    }
    private func save() {
        var draft = account
        draft.name = String(account.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(50))
        if draft.name.isEmpty { draft.name = account.tool.label }
        draft.rates = [:]
        for row in rates {
            let model = row.model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty, draft.rates[model] == nil, let price = row.price else {
                note = aiText("检查模型名称是否重复，并填写三项非负单价。", "Use unique model names and three nonnegative prices."); return
            }
            draft.rates[model] = price
        }
        if !draft.checkBalance { draft.base = "" }
        if draft.checkBalance && !draft.usesPlugin && key.contains(where: \.isWhitespace) { note = AIRelay.message(AIRelay.Failure.key); return }
        do { try AIMonitor.shared.save(draft, key: key); dismiss() }
        catch { note = AIRelay.message(error) }
    }
}
