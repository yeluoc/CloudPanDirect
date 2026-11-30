import CFNetwork
import SwiftUI
import UIKit

struct ContentView: View {

    @StateObject private var controller = TunnelController()
    @State private var showingEditor = false
    @State private var alertMessage: String?
    /// 代理流量日志（TRAFFIC 行）：哪条连接、走了哪个出口。
    @State private var trafficLines: [String] = []
    /// 导出的诊断文件（非空时弹系统分享面板）。
    @State private var exportFile: ExportFile?
    @State private var exportStatus: String?
    /// 顶部日志默认折叠，需要时才展开。
    @State private var showingTrafficLog = false
    /// v45：各分区默认收起。
    @State private var showingRules = false
    @State private var showingGateway = false
    @State private var showingScope = false
    @State private var showingExtLog = false
    /// v53：当前方案（底部导航切换）与两处结果折叠。
    @State private var profile: ProxyProfile = ProfileStore.load()
    @State private var showingSelfCheck = false
    @State private var showingProbeResult = false
    @State private var showingPreset = false
    /// 可编辑的网关列表。
    @State private var gatewayRows: [GatewayRow] = GatewayRow.rows(from: ConfigStore.loadGateway() ?? .cloudPanDirect)
    @State private var gatewaySaveNote: String?

    var body: some View {
        NavigationStack {
            List {
                DisclosureGroup(isExpanded: $showingTrafficLog) {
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
                    HStack {
                        Button("刷新") { refreshTrafficLog() }
                            .font(.caption)
                        Button("清空") {
                            ProxyLog.clearFile()
                            controller.refreshSystemProxy()
                            refreshTrafficLog()
                        }
                        .font(.caption)
                    }
                } label: {
                    HStack {
                        Text(controller.scope == .all ? "全局代理日志（最近 30 条）" : "代理日志（最近 30 条）")
                        Spacer()
                        Text(showingTrafficLog ? "收起" : "展开")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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

                DisclosureGroup(isExpanded: $showingRules) {
                    ForEach(RuleEngine.summaryLines(config: controller.config), id: \.self) { line in
                        Text(line)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                } label: {
                    Text("生效规则（\(RuleEngine.summaryLines(config: controller.config).count) 条）")
                }

                Section("配置") {
                    Button("编辑配置文件") {
                        showingEditor = true
                    }
                    Button("重新读取配置") {
                        controller.reloadConfig()
                    }
                    Button("查看内置配置（Mihomo X 原文）") {
                        showingPreset = true
                    }
                }

                DisclosureGroup(isExpanded: $showingGateway) {
                    Toggle("使用云盘直连网关", isOn: Binding(
                        get: { controller.gatewayEnabled },
                        set: { newValue in Task { await controller.applyGateway(newValue) } }
                    ))
                    .disabled(controller.isBusy)
                    ForEach($gatewayRows) { $row in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                TextField("名称", text: $row.name)
                                    .font(.system(.caption2, design: .monospaced))
                                    .frame(width: 74)
                                TextField("地址", text: $row.host)
                                    .font(.system(.caption2, design: .monospaced))
                                    .keyboardType(.numbersAndPunctuation)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                TextField("端口", text: $row.port)
                                    .font(.system(.caption2, design: .monospaced))
                                    .keyboardType(.numberPad)
                                    .frame(width: 48)
                                Button {
                                    removeGateway(row)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                            }
                            HStack(spacing: 12) {
                                Text(gatewayLatencyText(row))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(gatewayLatencyColor(row))
                                Button("测延迟") {
                                    Task { await controller.measureGateway(host: row.host, port: Int(row.port) ?? 443) }
                                }
                                .font(.caption2)
                                .buttonStyle(.borderless)
                                Button("用这个") { useGateway(row) }
                                    .font(.caption2)
                                    .buttonStyle(.borderless)
                                Spacer()
                            }
                        }
                    }
                    .onDelete { offsets in gatewayRows.remove(atOffsets: offsets) }
                    HStack(spacing: 12) {
                        Button("添加网关") {
                            gatewayRows.append(GatewayRow(name: "新网关", host: "", port: "443"))
                        }
                        .font(.caption)
                        Button("刷新全部延迟") {
                            Task { await controller.measureAllGateways(gatewayRows.compactMap { $0.endpoint }) }
                        }
                        .font(.caption)
                        Spacer()
                        Button("保存网关列表") { saveGatewayRows() }
                            .font(.caption)
                    }
                    if let gatewaySaveNote {
                        Text(gatewaySaveNote)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text("网关按顺序尝试，连不上自动换下一个；全部失败会回退直连（不免流，但不会断网）。改完点「保存网关列表」，重新连接后生效。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if profile.kind == .shouting {
                        Picker("手厅白名单后缀", selection: Binding(get: { profile.shoutingVariant },
                                                              set: { switchShoutingVariant($0) })) {
                            Text("A · pull.free.video.10010.com").tag(0)
                            Text("B · shoutingtoutiao3.10010.com").tag(1)
                        }
                        .pickerStyle(.segmented)
                        Text("A/B 只是免流标识不同，网关 IP 相同；换后缀要重连隧道才生效。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    Text("免流出口（\(profile.title) · 可编辑）")
                }

                DisclosureGroup(isExpanded: $showingScope) {
                    Toggle("全部站点走免流网关", isOn: Binding(
                        get: { controller.scope == .all },
                        set: { newValue in Task { await controller.applyScope(newValue ? .all : .matched) } }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.scope == .all
                         ? "每一台 App 的 HTTP/HTTPS 都先经本地代理，再由代理转给联通网关（全站免流尝试；网关连不上会自动回退直连）。"
                         : "所有 HTTP/HTTPS 仍经本地代理，但只有规则点名的域名（\(controller.config.matchHosts.isEmpty ? "当前未配置" : controller.config.matchHosts.joined(separator: "、"))）交给联通网关，其余由代理直连。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("隧道会接管默认路由（否则系统代理不生效）：HTTP/HTTPS 全部交给本地代理转发，顶栏日志逐条记录出口与耗时。代价是 UDP 与非 HTTP 的 TCP（游戏、语音）会被丢掉。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Toggle("接管默认路由（关掉后其它 App 恢复正常）", isOn: Binding(
                        get: { controller.takeOverRoute },
                        set: { newValue in Task { await controller.applyRouteTakeover(newValue) } }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.takeOverRoute
                         ? "开启：网页走本地代理（日志逐条）。代价是进隧道的 UDP / 私有协议被丢——腾讯视频离线下载、游戏、语音正是这类，会表现为「网页能开、App 没网」。"
                         : "关闭：隧道不抢任何流量，腾讯视频下载、游戏、语音全部正常；但系统代理不生效，网页也不走代理，日志会停。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("隧道不接管任何 IP 路由，所以打开这个开关也不会断网。代价是绕过系统代理的流量（HTTP/3、自定义协议）不会免流，仍然按原样直连。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } label: {
                    Text("代理范围")
                }

                Section("本次流量") {
                    HStack(spacing: 14) {
                        Text("当前免流 \(TrafficFormat.rate(controller.gatewayRateNow))")
                            .font(.caption).foregroundStyle(.green)
                        Text("当前计费 \(TrafficFormat.rate(controller.directRateNow))")
                            .font(.caption).foregroundStyle(.orange)
                        Spacer()
                        Text(controller.trafficSeries.isEmpty
                             ? "等待采样…"
                             : "最近 \(controller.trafficSeries.count) 秒")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let d = controller.diagnostics {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("免流（走网关）").font(.caption2).foregroundStyle(.secondary)
                                Text(d.trafficGatewayText)
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("计费（没走网关）").font(.caption2).foregroundStyle(.secondary)
                                Text(d.trafficDirectText)
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text("合计 \(d.trafficTotalText) · 免流占比 \(d.trafficRatioText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(d.trafficBreakdownText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("正在读隧道计数…（先刷新诊断）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button("刷新诊断") { Task { await controller.refreshDiagnostics() } }
                            .font(.caption)
                        Button("清零计数") { Task { await controller.resetTraffic() } }
                            .font(.caption)
                        Spacer()
                    }
                    Text("计数只算这条隧道真正转发的字节（上、下行都算）。断开隧道后归零。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("日志导出") {
                    Button {
                        Task { await exportLogs() }
                    } label: {
                        Label("导出诊断日志（发给作者定位没免流的站点）", systemImage: "square.and.arrow.up")
                    }
                    if let exportStatus {
                        Text(exportStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("导出的是纯文本单文件：设备与隧道状态、免流/计费总量、按域名汇总（每个域名走网关多少、直连多少）、最近 300 条连接明细，以及扩展日志全文。上面「按域名汇总」就是「哪些没免」的答案；用微信/AirDrop/存储到文件发回来即可。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("日志只保留最近 3000 行（约 768KB），攒太多会自动裁掉最旧的；清空日志会连这些一起清掉。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("诊断") {
                    Button("自检：请求是否走了代理") {
                        Task { await controller.runSelfTest() }
                    }
                    if controller.selfTestText != nil {
                        DisclosureGroup(isExpanded: $showingSelfCheck) {
                            if let text = controller.selfTestText {
                                Text(text)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        } label: {
                            Text("自检结果")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("直连测试：网关是否可用（不经隧道）") {
                        Task { await controller.runGatewayProbe() }
                    }
                    if controller.gatewayProbeText != nil || !controller.gatewayProbeResults.isEmpty {
                        DisclosureGroup(isExpanded: $showingProbeResult) {
                            if let text = controller.gatewayProbeText {
                                Text(text)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            ForEach(controller.gatewayProbeResults) { result in
                                Text(result.summary)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(result.reachable ? .green : .secondary)
                            }
                        } label: {
                            Text("直连测试结果（\(controller.gatewayProbeResults.count) 个网关）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let d = controller.diagnostics {
                        Text("App Group 可用：\(controller.appGroupAvailable ? "是" : "否")（否则扩展日志写不进也读不到）")
                        Text("本地日志条数：\(controller.logLineCount)")
                        Text("扩展运行：\(d.running ? "是" : "否")")
                        Text("网络设置下发：\(d.settingsApplied ? "成功" : "未完成")\(d.settingsApplied || d.lastError.isEmpty ? "" : "（原因：\(d.lastError)）")")
                        Text("代理范围：\(d.scopeText)")
                        Text("免流出口：\(d.gatewayText)")
                        Text("网关探测：\(d.gatewayProbe ?? "未测")（白名单域名 / 真实目标）")
                        Text("APK 出口探测：\(d.apkExitProbe ?? "未测")（220.181.7.1 五种形态）")
                        Text("网关出口：\(d.gatewayExits ?? "未测")（真正建成隧道的条数）")
                        Text("网关并发：\(d.gatewaySlot ?? "未测")（软上限，实测单网关 32 条并发全通）")
                        Text("流量细项：\(d.trafficBreakdownText)｜计费总量 \(d.trafficDirectText)")
                        Text("网关列表：\(d.gatewayServersText)")
                        Text("当前网关：\(d.activeGatewayText)")
                        Text("代理地址：\(d.listenHost):\(d.listenPort)")
                        Text("代理地址走法：\(d.addressModeText)")
                        Text("系统代理：\(controller.systemProxyText ?? "读取中…")")
                        Text("接管默认路由：\(d.fullTunnel ? "是" : "否")\(d.autoReverted == true ? "（已自动回退：系统没采纳代理）" : "")")
                        Text("隧道内网页 SYN：\(d.webSynLeaked ?? 0)（正常应为 0，非 0 说明 HTTP 连接绕过了代理）")
                        Text("隧道内 UDP 包：\(d.udpPackets ?? 0)（腾讯视频离线下载、QUIC、语音都在这类）")
                        Text("用户态栈：TCP \(d.usTcp ?? 0) 条 / UDP \(d.usUdp ?? 0) 个 / 丢弃 \(d.usDropped ?? 0)（非零=这些流量已被转发，不再丢）")
                        Text("用户态栈免流：走网关成功 \(d.usGwTcp ?? 0) / 失败 \(d.usGwFail ?? 0) / 直连 \(d.usDirect ?? 0) / 无域名直连 \(d.usHostMiss ?? 0)（成功=这些 TCP 已经走联通网关）")
                        Text("扩展出网：\(d.extProbe ?? "未测")（接管路由后扩展自己还能不能出网）")
                        Text("已绑定监听：\(d.boundHostsText)")
                        Text("改写域名：\(d.matchHostsText)")
                        Text("代理连接数：\(d.proxyConnections)")
                        Text("隧道内 IP 包：\(d.packetCount)（接管路由后只该有 UDP 等非 HTTP 流量）")
                        if !d.lastError.isEmpty {
                            Text("\(d.running ? "最近错误" : "扩展响应")：\(d.lastError)")
                        }
                        if let log = d.recentLog, !log.isEmpty {
                            DisclosureGroup(isExpanded: $showingExtLog) {
                                ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            } label: {
                                Text("扩展日志（App Group · 最近 \(log.count) 条）")
                                    .font(.caption)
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
                    Text("隧道会接管默认路由并下发系统代理（这是系统代理生效的前提），HTTP/HTTPS 全部经本地代理转发：命中规则的走联通网关，没命中的直连。UDP 与非 HTTP 的 TCP 不在代理范围内，会被丢掉——这是系统级代理方案的固有代价。若扩展发现隧道里有网页 SYN 泄漏且代理零连接（说明系统没采纳代理），会自动回退为不接管路由，保证设备仍能上网。首次使用需在系统设置里允许 VPN 配置，并在开发者证书处信任本应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(controller.config.name)
            .safeAreaInset(edge: .bottom) {
                profileTabBar
            }
            .sheet(isPresented: $showingPreset) {
                PresetConfigView(profile: profile)
            }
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
            .sheet(item: $exportFile) { file in
                ShareSheet(items: [file.url])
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

    /// 底部导航：左「联通云盘」右「手厅直连」，点一下切方案（写 App Group，重连隧道生效）。
    private var profileTabBar: some View {
        HStack(spacing: 0) {
            profileTabButton(.pan, systemImage: "externaldrive.connected.to.line.below")
            profileTabButton(.shouting, systemImage: "antenna.radiowaves.left.and.right")
        }
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func profileTabButton(_ kind: ProxyProfileKind, systemImage: String) -> some View {
        Button {
            switchProfile(kind)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                Text(kind.title)
                    .font(.caption2.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(profile.kind == kind ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    private func switchProfile(_ kind: ProxyProfileKind) {
        guard profile.kind != kind else { return }
        var next = profile
        next.kind = kind
        ProfileStore.save(next)
        profile = next
        gatewayRows = GatewayRow.rows(from: ConfigStore.loadGateway(next) ?? next.defaultPolicy)
        controller.reloadGatewayPolicy()
        gatewaySaveNote = "已切到「\(kind.title)」，重新连接隧道后生效"
    }

    private func switchShoutingVariant(_ variant: Int) {
        guard profile.shoutingVariant != variant else { return }
        var next = profile
        next.shoutingVariant = variant
        ProfileStore.save(next)
        profile = next
        gatewayRows = GatewayRow.rows(from: ConfigStore.loadGateway(next) ?? next.defaultPolicy)
        controller.reloadGatewayPolicy()
        gatewaySaveNote = "已切到「\(next.title)」\(variant == 0 ? "A" : "B")，重新连接隧道后生效"
    }

    private func removeGateway(_ row: GatewayRow) {
        gatewayRows.removeAll { $0.id == row.id }
    }

    private func useGateway(_ row: GatewayRow) {
        guard let endpoint = row.endpoint else {
            gatewaySaveNote = "地址或端口不合法，先改好再用"
            return
        }
        if let error = controller.setPreferredGateway(endpoint) {
            gatewaySaveNote = error
        } else {
            gatewaySaveNote = "已把「\(endpoint.name)」设为优先网关，重新连接隧道后生效"
        }
    }

    private func gatewayLatencyText(_ row: GatewayRow) -> String {
        let star = controller.preferredGatewayHost == row.host ? "★ " : ""
        guard let value = controller.gatewayLatency[row.host] else { return star + "延迟 未测" }
        switch value {
        case -1: return star + "延迟 测中…"
        case -2: return star + "延迟 不通"
        default: return star + "延迟 \(value)ms"
        }
    }

    private func gatewayLatencyColor(_ row: GatewayRow) -> Color {
        guard let value = controller.gatewayLatency[row.host] else { return Color.secondary }
        if value == -2 { return Color.red }
        if value >= 0 { return value <= 200 ? Color.green : Color.orange }
        return Color.secondary
    }

    /// 把编辑好的网关列表写回 App Group，隧道下次启动时读取。
    private func saveGatewayRows() {
        var servers: [GatewayEndpoint] = []
        for row in gatewayRows {
            guard let endpoint = row.endpoint else {
                gatewaySaveNote = "「\(row.name.isEmpty ? row.host : row.name)」的地址或端口不合法，先改好再保存"
                return
            }
            servers.append(endpoint)
        }
        guard !servers.isEmpty else {
            gatewaySaveNote = "至少要留一个网关"
            return
        }
        if let error = controller.saveGatewayServers(servers) {
            gatewaySaveNote = error
        } else {
            gatewaySaveNote = "已保存 \(servers.count) 个网关，重新连接隧道后生效"
        }
    }

    /// 汇总日志 → 生成文本文件 → 弹系统分享面板（可存到「文件」或用微信发回）。
    private func exportLogs() async {
        exportStatus = "正在汇总日志…"
        guard let url = await controller.exportLog() else {
            exportStatus = "导出失败：日志为空，或 App Group 不可用（看「诊断」里「App Group 可用」是否为否）"
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        exportStatus = "已生成 \(url.lastPathComponent)（\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))），点右上角分享发回即可"
        exportFile = ExportFile(url: url)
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

/// 可编辑的网关行（TextField 直接绑在它上面，点保存才写盘）。
struct GatewayRow: Identifiable {
    let id = UUID()
    var name: String
    var host: String
    var port: String

    static func rows(from policy: GatewayPolicy) -> [GatewayRow] {
        policy.servers.map { GatewayRow(name: $0.name, host: $0.host, port: String($0.port)) }
    }

    var endpoint: GatewayEndpoint? {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Int(port.trimmingCharacters(in: .whitespaces)),
              (1...65535).contains(value) else { return nil }
        return GatewayEndpoint(name: name.trimmingCharacters(in: .whitespaces).isEmpty ? trimmed : name, host: trimmed, port: value)
    }
}

/// 待分享的导出文件（URL 本身不满足 Identifiable，套一层给 `.sheet(item:)` 用）。
struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// 系统分享面板：AirDrop / 存储到「文件」/ 微信 都能把导出文件发出去。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 内置免流配置原文（Mihomo X v1.9.82 `data/proxies/*.yaml`）：只读展示，可导出。
struct PresetConfigView: View {
    let profile: ProxyProfile

    @Environment(\.dismiss) private var dismiss
    @State private var exportFile: ExportFile?

    private var text: String { ProfileYAML.text(for: profile) }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("\(profile.title) 配置原文")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导出") {
                        let url = FileManager.default.temporaryDirectory
                            .appendingPathComponent("\(profile.title).yaml")
                        try? text.write(to: url, atomically: true, encoding: .utf8)
                        exportFile = ExportFile(url: url)
                    }
                }
            }
            .sheet(item: $exportFile) { file in
                ShareSheet(items: [file.url])
            }
        }
    }
}
