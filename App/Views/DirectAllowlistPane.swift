import SwiftUI

/// v90：域名直连名单编辑器（三份名单按方案切换）。

struct DirectAllowlistView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var kind: ProxyProfileKind
    @State private var rows: [String]
    @State private var input = ""
    @State private var hint: String?

    /// v102u：默认从当前界面方案打开（旧实现读 ProfileStore，未落盘/内存切方案时会指错方案）。
    init(initialKind: ProxyProfileKind = ProfileStore.load().kind) {
        _kind = State(initialValue: initialKind)
        _rows = State(initialValue: DirectAllowlist.rawDomains(for: initialKind))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("方案", selection: Binding(get: { kind }, set: { switchKind($0) })) {
                        Text("云盘").tag(ProxyProfileKind.pan)
                        Text("反诈").tag(ProxyProfileKind.fraud)
                        Text("百度").tag(ProxyProfileKind.baidu)
                    }
                    .pickerStyle(.segmented)
                    Text("三份名单互不影响：隧道启动时只按当前方案那一份判断直连，日志采集也只写进当前方案那一份。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("按方案分开")
                }

                Section {
                    if rows.isEmpty {
                        Text("名单是空的：所有域名都会先试网关")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(rows, id: \.self) { domain in
                        HStack {
                            Text(domain).font(.callout.monospaced())
                            Spacer()
                            Text("后缀匹配")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { indexSet in
                        rows.remove(atOffsets: indexSet)
                        save()
                    }
                } header: {
                    Text("\(kind.title)名单（\(rows.count) 条）")
                } footer: {
                    Text("命中后一律直连，不再先试免流网关。按后缀匹配：填 bcebos.com 同时覆盖 x.bcebos.com；写成 *.example.com 或 .example.com 也认。")
                }

                Section {
                    HStack {
                        TextField("example.com", text: $input)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit { add() }
                        Button("添加") { add() }
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let hint {
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("保存后 2 秒内生效，扩展侧自动刷新，不用重连隧道。左滑可删除。")
                }

                Section {
                    Button("从日志自动补充（网关 403 的域名）") {
                        let added = DirectAllowlist.autoHarvest(from: ProxyLog.recentLines(limit: 4000), for: kind)
                        rows = DirectAllowlist.rawDomains(for: kind)
                        hint = added.isEmpty
                            ? "日志里没有新的 403 域名（已有的都在名单里）"
                            : "已补充 \(added.count) 条到\(kind.title)：" + added.joined(separator: "、")
                    }
                    Toggle("连接时自动补充", isOn: Binding(
                        get: { DirectAllowlist.autoHarvestEnabled },
                        set: { DirectAllowlist.autoHarvestEnabled = $0 }))
                } footer: {
                    Text("只认日志里 GATEWAY403 标记的目标：网关对某些域名一律回 403（如 *.bcebos.com），加进来只是省掉白等，流量仍会计费。采集结果按当前方案归档，不会串到另一份名单。")
                }
            }
            .navigationTitle("域名直连名单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("恢复默认") {
                        DirectAllowlist.reset(for: kind)
                        rows = DirectAllowlist.rawDomains(for: kind)
                        let defaults = DirectAllowlist.builtInDefaults(for: kind)
                        hint = defaults.isEmpty
                            ? "\(kind.title)没有预置名单（留空即可，靠日志采集或手动添加）"
                            : "已恢复默认：" + defaults.joined(separator: "、")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func switchKind(_ next: ProxyProfileKind) {
        guard next != kind else { return }
        kind = next
        rows = DirectAllowlist.rawDomains(for: next)
        hint = nil
        input = ""
    }

    private func add() {
        guard let value = DirectAllowlist.normalize(input) else {
            hint = "认不出来：只填域名，比如 bcebos.com，别带端口或路径"
            return
        }
        if rows.contains(value) {
            hint = "\(value) 已经在名单里了"
            input = ""
            return
        }
        rows.append(value)
        input = ""
        hint = nil
        save()
    }

    private func save() {
        DirectAllowlist.save(rows, for: kind)
        rows = DirectAllowlist.rawDomains(for: kind)
    }
}
