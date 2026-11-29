import CFNetwork
import SwiftUI

struct ContentView: View {

    @StateObject private var controller = TunnelController()
    @State private var showingEditor = false
    @State private var alertMessage: String?
    /// 代理流量日志（TRAFFIC 行）：哪条连接、走了哪个出口。
    @State private var trafficLines: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if trafficLines.isEmpty {
                        Text(controller.scope == .all
                             ? "全局代理已开启，但还没有流量经过。用 Safari 随便开个网页，这里会逐条出现：哪个站点 → 走了哪个网关、花了多少毫秒。"
                             : "当前是「仅规则域名」模式，只有命中规则的连接会进代理。打开下面「接管全部网页流量」，整机流量才会逐条记在这里。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(trafficLines, id: \.self) { line in
                            Text(line)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    HStack {
                        Text(controller.scope == .all ? "全局代理日志（最近 30 条）" : "代理日志（最近 30 条）")
                        Spacer()
                        Button("刷新") { refreshTrafficLog() }
                            .font(.caption)
                        Button("清空") {
                            ProxyLog.clearFile()
                            controller.refreshSystemProxy()
                    refreshTrafficLog()
                        }
                        .font(.caption)
                    }
                }

                Section("状态") {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(controller.isActive ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(controller.statusText)
                                .font(.headline)
                            Text(controller.config.note.isEmpty ? controller.config.name : controller.config.note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if controller.isBusy {
                            ProgressView()
                        }
                    }
                    Toggle("启用隧道", isOn: tunnelBinding)
                        .disabled(controller.isBusy)
                }

                Section("生效规则") {
                    ForEach(RuleEngine.summaryLines(config: controller.config), id: \.self) { line in
                        Text(line)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                }

                Section("配置") {
                    Button("编辑配置文件") {
                        showingEditor = true
                    }
                    Button("重新读取配置") {
                        controller.reloadConfig()
                    }
                }

                Section("免流出口") {
                    Toggle("使用云盘直连网关", isOn: Binding(
                        get: { controller.gatewayEnabled },
                        set: { newValue in Task { await controller.applyGateway(newValue) } }
                    ))
                    .disabled(controller.isBusy)
                    Text("取自 Mihomo X v1.9.82《云盘直连》：TCP 连到联通网关，用 CONNECT \(GatewayPolicy.cloudPanDirect.pathHost):443 建隧道，命中规则的流量从这里出去。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(GatewayPolicy.cloudPanDirect.servers, id: \.name) { server in
                        Text("\(server.name)  \(server.host):\(server.port)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text("网关按顺序尝试，连不上自动换下一个；全部失败会回退直连（不免流，但不会断网）。重新连接后生效。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("代理地址") {
                    Toggle("用隧道地址 198.18.0.1（实验）", isOn: Binding(
                        get: { controller.proxyAddressMode == .tunnel },
                        set: { newValue in
                            Task { await controller.applyProxyAddressMode(newValue ? .tunnel : .loopback) }
                        }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.proxyAddressMode == .tunnel
                         ? "系统代理指向 198.18.0.1:7078，并把该地址的 /32 纳入隧道路由——让系统认为「代理就在隧道里」。绑定失败会自动回落到 127.0.0.1。"
                         : "系统代理指向 127.0.0.1:7078，不接管任何路由。若自检显示代理没生效，切到隧道地址再试。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("切换后需重新连接隧道。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("代理范围") {
                    Toggle("接管全部网页流量", isOn: Binding(
                        get: { controller.scope == .all },
                        set: { newValue in Task { await controller.applyScope(newValue ? .all : .matched) } }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.scope == .all
                         ? "所有 App 的 HTTP/HTTPS 都交给本地代理：命中规则的改写后走免流通道，没命中的按原样直连。"
                         : "只代理规则里点名的域名（\(controller.config.matchHosts.isEmpty ? "当前未配置" : controller.config.matchHosts.joined(separator: "、"))），其它 App 完全不受影响。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(controller.scope == .all
                         ? "已接管全部网页流量：每个 App 的 HTTP/HTTPS 都先经本地代理，命中规则的走网关，没命中的直连；顶部「全局代理日志」逐条记录每条连接的出口与耗时。"
                         : "打开后顶部日志会变成「全局代理日志」，整机每一条 HTTP/HTTPS 连接都会记下出口。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("隧道不接管任何 IP 路由，所以打开这个开关也不会断网。代价是绕过系统代理的流量（HTTP/3、自定义协议）不会免流，仍然按原样直连。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("诊断") {
                    Button("刷新诊断") {
                        Task { await controller.refreshDiagnostics() }
                    }
                    Button("自检：请求是否走了代理") {
                        Task { await controller.runSelfTest() }
                    }
                    Button("直连测试：五个网关是否可用（不经隧道）") {
                        Task { await controller.runGatewayProbe() }
                    }
                    if let text = controller.selfTestText {
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let text = controller.gatewayProbeText {
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(controller.gatewayProbeResults) { result in
                        Text(result.summary)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(result.reachable ? .green : .secondary)
                    }
                    if let d = controller.diagnostics {
                        Text("App Group 可用：\(controller.appGroupAvailable ? "是" : "否")（否则扩展日志写不进也读不到）")
                        Text("本地日志条数：\(controller.logLineCount)")
                        Text("扩展运行：\(d.running ? "是" : "否")")
                        Text("网络设置下发：\(d.settingsApplied ? "成功" : "未完成")")
                        Text("代理范围：\(d.scopeText)")
                        Text("免流出口：\(d.gatewayText)")
                        Text("网关列表：\(d.gatewayServersText)")
                        Text("当前网关：\(d.activeGatewayText)")
                        Text("代理地址：\(d.listenHost):\(d.listenPort)")
                        Text("代理地址走法：\(d.addressModeText)")
                        Text("系统代理：\(controller.systemProxyText ?? "读取中…")")
                        Text("已绑定监听：\(d.boundHostsText)")
                        Text("改写域名：\(d.matchHostsText)")
                        Text("代理连接数：\(d.proxyConnections)")
                        Text("隧道内 IP 包：\(d.packetCount)（正常应为 0）")
                        if !d.lastError.isEmpty {
                            Text("\(d.running ? "最近错误" : "扩展响应")：\(d.lastError)")
                        }
                        if let log = d.recentLog, !log.isEmpty {
                            Text("扩展日志（App Group · 最近 \(log.count) 条）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(controller.diagnosticHint)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("使用说明") {
                    Text("隧道只下发系统代理，不接管任何 IP 路由，因此打开后设备照常有网。免流改写只作用在规则点名的域名上，命中后改投免流 IP；没命中的请求原样直连。首次使用需在系统设置里允许 VPN 配置，并在开发者证书处信任本应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(controller.config.name)
            .sheet(isPresented: $showingEditor) {
                ConfigEditorView(
                    initialText: ConfigStore.rawJSON(),
                    onSave: { text in
                        let result = controller.saveConfigText(text)
                        switch result {
                        case .success:
                            return nil
                        case .failure(let error):
                            return error.errorDescription ?? "保存失败"
                        }
                    }
                )
            }
            .alert("提示", isPresented: alertBinding) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .onChange(of: controller.errorMessage) { newValue in
                if let newValue {
                    alertMessage = newValue
                    controller.errorMessage = nil
                }
            }
            .task {
                while !Task.isCancelled {
                    refreshTrafficLog()
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    /// 从 App Group 的 proxy.log 里挑出 TRAFFIC 行，转成「时间 目标 → 出口」。
    private func refreshTrafficLog() {
        let lines = ProxyLog.recentLines(limit: 300)
        var out: [String] = []
        for line in lines where line.contains(" TRAFFIC ") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            if parts.count == 3 {
                let body = parts[2].replacingOccurrences(of: "TRAFFIC ", with: "")
                out.append("\(parts[0])  \(body)")
            } else {
                out.append(line)
            }
        }
        trafficLines = Array(out.suffix(30).reversed())
    }

    private var tunnelBinding: Binding<Bool> {
        Binding(
            get: { controller.isActive },
            set: { newValue in
                Task {
                    if newValue {
                        await controller.start()
                    } else {
                        controller.stop()
                    }
                }
            }
        )
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { newValue in
                if !newValue { alertMessage = nil }
            }
        )
    }
}

/// 直接编辑与 `svpn.json` 同构的配置文本，保存前会做结构与取值校验。
struct ConfigEditorView: View {

    let initialText: String
    let onSave: (String) -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.3))
                    )
            }
            .padding()
            .navigationTitle("svpn.json")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let message = onSave(text) {
                            errorText = message
                        } else {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                if text.isEmpty { text = initialText }
            }
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
