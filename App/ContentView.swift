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
    /// v88：生效规则摘要按「当前方案」缓存一份，切换方案/展开面板/改完配置时刷新，
/// 不再每次 body 重算两遍（原来 label 与内容各算一次 summaryLines，等于每帧解析两次 matchHosts）。
    @State private var ruleLines: [String] = []
    /// 顶部日志默认折叠，需要时才展开。
    @State private var showingTrafficLog = false
    /// v45：各分区默认收起。
    @State private var showingRules = false
    @State private var showingScope = false
    @State private var showingExtLog = false
    /// v57：运行诊断整段（App Group → 隧道内 IP 包）折叠，默认收起。
    @State private var showingDiagDetail = false
    /// v53：当前方案（底部导航切换）与两处结果折叠。
    @State private var profile: ProxyProfile = ProfileStore.load()
    @State private var showingPreset = false
    @State private var showingLiveLog = false
    /// v77：计费异常日志查看器。
    @State private var showingBillingLogs = false
    /// v79：域名直连名单编辑器。
    @State private var showingDirectAllowlist = false
    /// v67：隧道内丢 QUIC（UDP 443）开关。存 App Group，扩展侧 2 秒刷新一次，拨完不用重开隧道。
    @AppStorage("us.dropQUIC", store: UserDefaults(suiteName: AppGroup.identifier)) private var dropQUIC = false
    /// v84：每条网关并发上限（4–32，默认 8）。总容量 = 该值 × 网关数，扩展侧 2 秒跟随，不用重连。
    @AppStorage("gateway.slotsPerHost", store: UserDefaults(suiteName: AppGroup.identifier)) private var gatewaySlotsPerHost = GatewaySlotPreference.defaultPerHost
    /// 可编辑的网关列表。
    @State private var panRows: [GatewayRow] = GatewayRow.rows(from: ConfigStore.loadGateway(ProxyProfile(kind: .pan)) ?? GatewayPolicy.cloudPanDirect)
    @State private var fraudRows: [GatewayRow] = GatewayRow.rows(from: ConfigStore.loadGateway(ProxyProfile(kind: .fraud)) ?? GatewayPolicy.fraudDirectA)
    /// v88：百度直连的网关列表（17 个出口，照 Mihomo 配置）。
    @State private var baiduRows: [GatewayRow] = GatewayRow.rows(from: ConfigStore.loadGateway(ProxyProfile(kind: .baidu)) ?? GatewayPolicy.baiduDirect)
    @State private var showingPanGateway = false
    @State private var showingFraudGateway = false
    @State private var showingBaiduGateway = false
    @State private var fraudVariant: Int = ProfileStore.load().fraudVariant
    @State private var fraudSuffixA: String = ProfileStore.load().fraudSuffixA
    @State private var fraudSuffixB: String = ProfileStore.load().fraudSuffixB
    @State private var draftSuffixA: String = ProfileStore.load().fraudSuffixA
    @State private var draftSuffixB: String = ProfileStore.load().fraudSuffixB
    @State private var editingKind: ProxyProfileKind = .pan
    @State private var gatewaySaveNote: String?
    /// v57：启动隧道后自检不通过时的提示。
    @State private var selfCheckAlert: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if showingTrafficLog {
                        HStack(spacing: 18) {
                            Spacer()
                            Button("刷新") { refreshTrafficLog() }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            Button("清空") {
                                ProxyLog.clearFile()
                                controller.refreshSystemProxy()
                                refreshTrafficLog()
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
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
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text(controller.scope == .all ? "全局代理日志（最近 15 条）" : "代理日志（最近 15 条）")
                        Spacer()
                        Button {
                            showingTrafficLog.toggle()
                        } label: {
                            Image(systemName: showingTrafficLog ? "chevron.down" : "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Section("状态") {
                    tunnelRow(.pan)
                    tunnelRow(.fraud)
                    tunnelRow(.baidu)
                }

                DisclosureGroup(isExpanded: $showingRules) {
                    ForEach(ruleLines, id: \.self) { line in
                        Text(line)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                } label: {
                    Text("生效规则（\(ruleLines.count) 条）")
                }
                .onChange(of: showingRules) { expanded in
                    if expanded { refreshRules() }
                }
                .onChange(of: profile.kind) { _ in refreshRules() }
                .onAppear { refreshRules() }

                Section("配置") {
                    Button {
                        editingKind = .pan
                        showingEditor = true
                    } label: {
                        HStack {
                            Text("编辑云盘配置（svpn.json）")
                            Spacer()
                            if controller.isActive && profile.kind == .pan {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    Button {
                        editingKind = .fraud
                        showingEditor = true
                    } label: {
                        HStack {
                            Text("编辑反诈配置（fraud-svpn.json）")
                            Spacer()
                            if controller.isActive && profile.kind == .fraud {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    Button {
                        editingKind = .baidu
                        showingEditor = true
                    } label: {
                        HStack {
                            Text("编辑百度配置（baidu-svpn.json）")
                            Spacer()
                            if controller.isActive && profile.kind == .baidu {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    Button("当前使用的配置") {
                        showingPreset = true
                    }
                    Button("域名直连名单") {
                        showingDirectAllowlist = true
                    }
                    // v67：QUIC 在隧道里只能直连转发（免不了流、还常卡）。丢掉 UDP 443，App 退回 TCP 走网关。
                    Toggle(isOn: $dropQUIC) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("隧道内丢弃 QUIC（UDP 443）")
                            Text("丢掉 QUIC 后 App 会退回 TCP、走网关，视频更容易播且照样免流；语音/视频通话这类实时业务可能受影响。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    // v84：网关并发上限可调。诊断里「超发 N 次」就是排队次数，调大能直接减少排队。
                    Stepper(value: $gatewaySlotsPerHost,
                            in: GatewaySlotPreference.minimum...GatewaySlotPreference.maximum,
                            step: 2) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("每条网关并发 \(gatewaySlotsPerHost) 条（总容量 \(gatewaySlotsPerHost * max(1, controller.diagnostics?.gatewayServers?.count ?? 1))）")
                                .font(.callout)
                            Text("上限打满后多出来的连接只能排队等槽位，表现为握手变慢。改完 2 秒内生效，不用重连。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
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
                    // v76：计费守护——超阈值就报警、存异常日志、自动重启隧道，并把「谁在花计费流量」列出来。
                    if let alertText = controller.billingAlert {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("计费异常").font(.footnote.weight(.semibold)).foregroundStyle(.red)
                            Text(alertText)
                                .font(.caption2)
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            Button("清除") { controller.clearBillingAlert() }
                                .font(.caption2)
                        }
                        .padding(.vertical, 2)
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("计费守护（超阈值报警并重启）").font(.callout)
                            Text("计费流量每跨过一次阈值：本地通知 + 存异常日志 + 自动重启隧道；30 分钟内只触发一次。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $controller.billingGuardEnabled)
                            .labelsHidden()
                    }
                    Stepper("阈值 \(controller.billingThresholdMB) MB",
                            value: $controller.billingThresholdMB,
                            in: 20...2000,
                            step: 20)
                        .font(.callout)
                    // v77：维护性入口——历史上触发过哪些、原因是什么，都在这里翻。
                    Button {
                        showingBillingLogs = true
                    } label: {
                        Label("查看计费异常日志", systemImage: "doc.text.magnifyingglass")
                            .font(.callout)
                    }
                    if let d = controller.diagnostics {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("免流（走网关）").font(.caption2).foregroundStyle(.secondary)
                                Text(TrafficFormat.bytes(controller.liveGatewayBytes))
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("计费（没走网关）").font(.caption2).foregroundStyle(.secondary)
                                Text(TrafficFormat.bytes(controller.liveDirectBytes))
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text(controller.trafficSummaryText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(d.trafficBreakdownText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(controller.diagnosticsNote ?? "正在读隧道计数…（开隧道后自动更新）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Text("当前 IP")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(controller.currentIP ?? "读取中…")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                    }
                    if controller.currentIP == nil, let note = controller.currentIPNote {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text("计数只算这条隧道真正转发的字节（上、下行都算）。断开隧道后归零。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                gatewaySection(.pan, isExpanded: $showingPanGateway, rows: $panRows)
                gatewaySection(.fraud, isExpanded: $showingFraudGateway, rows: $fraudRows)
                gatewaySection(.baidu, isExpanded: $showingBaiduGateway, rows: $baiduRows)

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

                Section("日志导出") {
                    Button {
                        Task { await exportLogs() }
                    } label: {
                        Label("导出诊断日志", systemImage: "square.and.arrow.up")
                    }
                    // v66：不导出也能看——直接读 App Group 里的 proxy.log，尾部 800 行。
                    Button {
                        showingLiveLog = true
                    } label: {
                        Label("查看当前日志", systemImage: "doc.text.magnifyingglass")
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
                    if let text = controller.selfTestText {
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let d = controller.diagnostics {
                        DisclosureGroup(isExpanded: $showingDiagDetail) {
                            Text("App Group 可用：\(controller.appGroupAvailable ? "是" : "否")（否则扩展日志写不进也读不到）")
                            Text("本地日志条数：\(controller.logLineCount)")
                            Text("扩展运行：\(d.running ? "是" : "否")")
                            Text("网络设置下发：\(d.settingsApplied ? "成功" : "未完成")\(d.settingsApplied || d.lastError.isEmpty ? "" : "（原因：\(d.lastError)）")")
                            Text("代理范围：\(d.scopeText)")
                            Text("免流出口：\(d.gatewayText)")
                            Text("网关探测：\(d.gatewayProbe ?? "未测")（白名单域名 / 真实目标）")
                            Text("APK 出口探测：\(d.apkExitProbe ?? "未测")（220.181.7.1 五种形态）")
                            Text("网关出口：\(d.gatewayExits ?? "未测")（真正建成隧道的条数）")
                            Text("网关并发：\(d.gatewaySlot ?? "未测")（软上限，可在上方调；实测单网关 32 条并发全通）")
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
                            Text("用户态栈免流：走网关成功 \(d.usGwTcp ?? 0) / 失败 \(d.usGwFail ?? 0) / 直连 \(d.usDirect ?? 0)（成功=这些 TCP 已经走联通网关）")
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
                        } label: {
                            Text("运行诊断（App Group / 扩展 / 路由 / 计数）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(controller.diagnosticHint)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    HStack {
                        Spacer()
                        Button("一键清除缓存") {
                            Task { await clearCache() }
                        }
                        .font(.callout)
                        Spacer()
                    }
                }

                Section("使用说明") {
                    Text("隧道会接管默认路由并下发系统代理（这是系统代理生效的前提），HTTP/HTTPS 全部经本地代理转发：命中规则的走联通网关，没命中的直连。UDP 与非 HTTP 的 TCP 不在代理范围内，会被丢掉——这是系统级代理方案的固有代价。若扩展发现隧道里有网页 SYN 泄漏且代理零连接（说明系统没采纳代理），会自动回退为不接管路由，保证设备仍能上网。首次使用需在系统设置里允许 VPN 配置，并在开发者证书处信任本应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("联通直连")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.immediately)
            .sheet(isPresented: $showingLiveLog) {
                LiveLogView()
            }
            .sheet(isPresented: $showingPreset) {
                PresetConfigView(profile: profile)
            }
            .sheet(isPresented: $showingEditor) {
                ConfigEditorView(
                    title: profileOf(editingKind).kind.configFileName,
                    initialText: ConfigStore.rawJSON(for: profileOf(editingKind)),
                    onSave: { text in
                        let result = controller.saveConfigText(text, for: profileOf(editingKind))
                        switch result {
                        case .success:
                            // v88：改完配置立即重建「生效规则」，否则面板还停在启动隧道时的旧规则。
                            refreshRules()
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
            .sheet(isPresented: $showingBillingLogs) {
                BillingAlertLogView()
            }
            .sheet(isPresented: $showingDirectAllowlist) {
                DirectAllowlistView()
            }
            .alert("自检结果", isPresented: selfCheckAlertBinding) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(selfCheckAlert ?? "")
            }
            .onChange(of: controller.errorMessage) { newValue in
                if let newValue {
                    alertMessage = newValue
                    controller.errorMessage = nil
                }
            }
            .task {
                var tick = 0
                while !Task.isCancelled {
                    tick += 1
                    // v86（评审 MINOR）：原来每 2 秒在主线程读 300 行日志，降到 6 秒一次，与诊断错开 tick。
                    if tick % 3 == 1 { refreshTrafficLog() }
                    // v85：每 3 个采样（约 6 秒）主动补一次诊断。原来只在连上/点按钮时读，
                    // 一旦那次消息丢了，界面就一直是「正在读隧道计数」。
                    if tick % 3 == 0 { await controller.refreshDiagnostics() }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            .task {
                await controller.fetchCurrentIP()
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
        trafficLines = Array(out.suffix(15).reversed())
    }

    // MARK: - 三方案：隧道开关 / 网关编辑

    private func profileOf(_ kind: ProxyProfileKind) -> ProxyProfile {
        ProxyProfile(kind: kind, fraudVariant: fraudVariant)
    }

    /// v88：按「当前方案」取配置与网关，重建生效规则摘要。
    /// 切方案、展开面板、改完配置/后缀/网关都会调它 —— 面板因此会跟着变，不再一直显示启动隧道时的旧规则。
    private func refreshRules() {
        let current = profile
        ruleLines = RuleEngine.summaryLines(config: ConfigStore.load(profile: current),
                                            gateway: ConfigStore.loadGateway(current))
    }

    /// 一条隧道开关：打开哪条，扩展就用哪套配置与出口。
    private func tunnelRow(_ kind: ProxyProfileKind) -> some View {
        Toggle(isOn: Binding(
            get: { controller.isActive && profile.kind == kind },
            set: { newValue in
                Task {
                    if newValue {
                        await enableTunnel(kind)
                    } else {
                        controller.stop()
                    }
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(controller.isActive && profile.kind == kind
                              ? Color.green
                              : Color.secondary.opacity(0.35))
                        .frame(width: 9, height: 9)
                    Text(kind == .pan ? "云盘直连" : (kind == .fraud ? "反诈直连" : "百度直连"))
                        .font(.headline)
                    if controller.isBusy && profile.kind == kind {
                        ProgressView()
                            .scaleEffect(0.6)
                    }
                }
                Text(tunnelSubtitle(kind))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(controller.isBusy)
    }

    /// 三条隧道的副标题：配置文件名 + 免流身份 + 出口数量，避免三行看起来一样。
    private func tunnelSubtitle(_ kind: ProxyProfileKind) -> String {
        let gatewayCount = gatewayRows(kind).count
        switch kind {
        case .pan:
            return "配置 svpn.json · 后缀 hydownload.pan.wo.cn · \(gatewayCount) 个网关"
        case .fraud:
            return "配置 fraud-svpn.json · 后缀 \(fraudVariant == 0 ? fraudSuffixA : fraudSuffixB) · \(gatewayCount) 个网关"
        case .baidu:
            return "配置 baidu-svpn.json · 请求头 Host 153.3.236.22:443 + X-T5-Auth · \(gatewayCount) 个出口"
        }
    }

    /// 打开哪条隧道就用哪套方案：先把方案落盘，扩展启动时才读得到对应配置与出口。
    private func enableTunnel(_ kind: ProxyProfileKind) async {
        if controller.isActive && profile.kind != kind {
            controller.stop()
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        var next = profile
        next.kind = kind
        next.fraudVariant = fraudVariant
        ProfileStore.save(next)
        profile = next
        controller.reloadConfig()
        controller.reloadGatewayPolicy()
        // v59：开隧道前先刷新这套出口的延迟，挑最低的那个网关再启动。
        await pickFastestGateway(kind)
        await controller.start()
        // v58：等隧道真正连上再自检（start() 返回时通常还在 connecting），连不上也要给提示。
        if await waitForTunnelActive() {
            await runLaunchSelfCheck()
        } else {
            selfCheckAlert = "隧道一直没连上（系统没报告「已连接」），这次没有自检。\n\n怎么办：①确认当前是联通流量、不是 WiFi；②到「设置 → 通用 → VPN 与设备管理」允许本 App 的 VPN 配置；③断开重开一次；④仍不行就展开「免流出口」点「刷新全部延迟」，换一个延迟低的网关。"
        }
        await controller.fetchCurrentIP()
    }

    /// v59：开隧道前先跑一遍这套方案的「刷新全部延迟」，把最低延迟的网关设为优先。
    private func pickFastestGateway(_ kind: ProxyProfileKind) async {
        let rows = gatewayRows(kind)
        let endpoints = rows.compactMap { $0.endpoint }
        guard !endpoints.isEmpty else { return }
        gatewaySaveNote = "开隧道前先测这套出口的延迟（\(endpoints.count) 个）…"
        await withTaskGroup(of: Void.self) { group in
            for endpoint in endpoints {
                group.addTask { [controller] in
                    await controller.measureGateway(host: endpoint.host, port: endpoint.port, kind: kind)
                }
            }
        }
        let best = rows
            .compactMap { row -> (row: GatewayRow, ms: Int)? in
                guard let ms = controller.gatewayLatency[row.host], ms >= 0 else { return nil }
                return (row, ms)
            }
            .min(by: { $0.ms < $1.ms })
        if let best, let endpoint = best.row.endpoint {
            if let error = controller.setPreferredGateway(endpoint, for: profile) {
                gatewaySaveNote = "最快是 \(best.row.host)（\(best.ms)ms），但写盘失败：\(error)"
            } else {
                gatewaySaveNote = "已选最快网关 \(best.row.host)（\(best.ms)ms），开始打开隧道…"
            }
        } else {
            gatewaySaveNote = "这套出口这次都没测通（或全超时），按原来的网关开隧道…"
        }
        if kind == .pan {
            panRows = sortedRowsByLatency(panRows)
        } else if kind == .fraud {
            fraudRows = sortedRowsByLatency(fraudRows)
        } else {
            baiduRows = sortedRowsByLatency(baiduRows)
        }
    }

    /// 当前方案的网关行（编辑、测延迟都从这里取）。
    private func gatewayRows(_ kind: ProxyProfileKind) -> [GatewayRow] {
        switch kind {
        case .pan: return panRows
        case .fraud: return fraudRows
        case .baidu: return baiduRows
        }
    }

    /// 方案在界面上的短名（“云盘/反诈/百度”）。
    private func shortName(_ kind: ProxyProfileKind) -> String {
        switch kind {
        case .pan: return "云盘"
        case .fraud: return "反诈"
        case .baidu: return "百度"
        }
    }

    /// 轮询等隧道进入「已连接」（最多 8 秒）。
    private func waitForTunnelActive(seconds: Double = 8) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if controller.isActive { return true }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return controller.isActive
    }

    private func runLaunchSelfCheck() async {
        await controller.runSelfTest()
        guard let text = controller.selfTestText else { return }
        guard !text.hasPrefix("系统代理已生效") else { return }
        selfCheckAlert = SelfCheckAdvice.text(for: text)
    }

    /// 提交 A/B 后缀：写进 profile + 把已存的反诈配置里旧后缀替换掉。
    private func commitSuffixes() {
        let a = draftSuffixA.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = draftSuffixB.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !b.isEmpty else {
            gatewaySaveNote = "后缀不能为空"
            return
        }
        let oldA = fraudSuffixA
        let oldB = fraudSuffixB
        guard a != oldA || b != oldB else {
            gatewaySaveNote = "后缀没变，不用保存"
            return
        }
        fraudSuffixA = a
        fraudSuffixB = b
        draftSuffixA = a
        draftSuffixB = b
        var next = profile
        next.kind = profile.kind
        next.fraudVariant = fraudVariant
        next.fraudSuffixA = a
        next.fraudSuffixB = b
        ProfileStore.save(next)
        profile = next

        var notes: [String] = []
        if a != oldA, let error = controller.syncFraudSuffix(from: oldA, to: a) { notes.append(error) }
        if b != oldB, let error = controller.syncFraudSuffix(from: oldB, to: b) { notes.append(error) }
        refreshRules()
        gatewaySaveNote = notes.isEmpty
            ? "反诈后缀已更新，反诈配置里跟着改了（回上面「当前使用的配置」可见）；重连反诈隧道后生效"
            : notes.joined(separator: "；")
    }

    private func saveFraudVariant(_ variant: Int) {
        guard fraudVariant != variant else { return }
        let oldSuffix = fraudVariant == 0 ? fraudSuffixA : fraudSuffixB
        let newSuffix = variant == 0 ? fraudSuffixA : fraudSuffixB
        fraudVariant = variant
        var next = profile
        next.fraudVariant = variant
        ProfileStore.save(next)
        profile = next
        fraudRows = GatewayRow.rows(from: ConfigStore.loadGateway(next) ?? next.defaultPolicy)
        controller.reloadGatewayPolicy()
        // v60：切 A/B 后把已存反诈配置的 first 后缀同步成当前变体，
        // 否则「当前使用的配置」里仍显示上一个变体的后缀（握手本来就用 activeSuffix，这里只是让配置与实际一致）。
        if oldSuffix != newSuffix, let error = controller.syncFraudSuffix(from: oldSuffix, to: newSuffix) {
            gatewaySaveNote = "后缀同步失败：\(error)"
        }
        refreshRules()
        if controller.isActive && profile.kind == .fraud {
            gatewaySaveNote = "已切到 \(variant == 0 ? "A" : "B")，正在重启反诈隧道（间隔 2 秒）…"
            Task {
                controller.stop()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await controller.start()
            }
        } else {
            gatewaySaveNote = "反诈后缀已切到 \(variant == 0 ? "A" : "B")，重新打开反诈隧道后生效"
        }
    }

    private func removeGateway(_ kind: ProxyProfileKind, _ row: GatewayRow) {
        switch kind {
        case .pan: panRows.removeAll { $0.id == row.id }
        case .fraud: fraudRows.removeAll { $0.id == row.id }
        case .baidu: baiduRows.removeAll { $0.id == row.id }
        }
    }

    private func useGateway(_ kind: ProxyProfileKind, _ row: GatewayRow) {
        guard let endpoint = row.endpoint else {
            gatewaySaveNote = "地址或端口不合法，先改好再用"
            return
        }
        if let error = controller.setPreferredGateway(endpoint, for: profileOf(kind)) {
            gatewaySaveNote = error
        } else {
            gatewaySaveNote = "已把「\(endpoint.name)」设为\(shortName(kind))的优先网关，重连隧道后生效"
        }
    }

    private func gatewayLatencyText(_ kind: ProxyProfileKind, _ row: GatewayRow) -> String {
        let star = (kind == profile.kind && controller.preferredGatewayHost == row.host) ? "★ " : ""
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

    private func saveGatewayRows(_ kind: ProxyProfileKind, _ rows: [GatewayRow]) {
        var servers: [GatewayEndpoint] = []
        for row in rows {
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
        if let error = controller.saveGatewayServers(servers, for: profileOf(kind)) {
            gatewaySaveNote = error
        } else {
            gatewaySaveNote = "已保存 \(servers.count) 个\(shortName(kind))网关，重连隧道后生效"
            refreshRules()
        }
    }

    @ViewBuilder
    private func gatewaySection(_ kind: ProxyProfileKind,
                                isExpanded: Binding<Bool>,
                                rows: Binding<[GatewayRow]>) -> some View {
        Section {
            HStack(spacing: 8) {
                Button {
                    isExpanded.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text("免流出口（\(kind == .pan ? "云盘直连" : (kind == .fraud ? "反诈直连" : "百度直连"))）")
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
                if isExpanded.wrappedValue {
                    Button("刷新全部延迟") {
                        Task {
                            await controller.measureAllGateways(rows.wrappedValue.compactMap { $0.endpoint }, kind: kind)
                            rows.wrappedValue = sortedRowsByLatency(rows.wrappedValue)
                        }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .padding(.trailing, 12)
                }
                Button {
                    isExpanded.wrappedValue.toggle()
                } label: {
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            if isExpanded.wrappedValue {
            ForEach(rows) { $row in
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
                        // v58：正在使用的网关，在「端口」与「删除」之间点一个绿点。
                        Circle()
                            .fill(isCurrentGateway(kind, row) ? Color.green : Color.clear)
                            .frame(width: 8, height: 8)
                            .padding(.horizontal, 2)
                        Button {
                            removeGateway(kind, row)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                    }
                    HStack(spacing: 12) {
                        Text(gatewayLatencyText(kind, row))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(gatewayLatencyColor(row))
                        Button("测延迟") {
                            Task { await controller.measureGateway(host: row.host, port: Int(row.port) ?? 443, kind: kind) }
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                        Button("用这个") { useGateway(kind, row) }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                        Spacer()
                    }
                }
            }
            .onDelete { offsets in rows.wrappedValue.remove(atOffsets: offsets) }
            if kind == .fraud {
                Picker("用哪套后缀", selection: Binding(get: { fraudVariant },
                                                  set: { saveFraudVariant($0) })) {
                    Text("A").tag(0)
                    Text("B").tag(1)
                }
                .pickerStyle(.segmented)
                HStack(spacing: 6) {
                    Text("A")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    TextField("A 后缀", text: $draftSuffixA)
                        .font(.system(.caption2, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                HStack(spacing: 6) {
                    Text("B")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    TextField("B 后缀", text: $draftSuffixB)
                        .font(.system(.caption2, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Button("保存反诈后缀") { commitSuffixes() }
                    .font(.caption)
                Text("后缀就是 CONNECT 里 `@` 后面那段白名单域名。A 默认 dm.wo.com.cn，B 默认 dm.wo.com.cn:18080（B 是带端口的变体）。改完点保存，会一起写进反诈配置的 https 模板，「当前使用的配置」里能看到。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("添加网关") {
                    rows.wrappedValue.append(GatewayRow(name: "新网关", host: "", port: "443"))
                }
                .font(.caption)
                .buttonStyle(.borderless)
                Spacer()
                Button("保存网关列表") {
                    saveGatewayRows(kind, rows.wrappedValue)
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
            .listRowSeparator(.hidden)
            if let gatewaySaveNote {
                Text(gatewaySaveNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("\(shortName(kind))这套出口按顺序尝试，连不上自动换下一个，走完一圈才回退直连。改完点「保存网关列表」，重连隧道后生效。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }

    /// v57：这一行网关是不是当前正在用的（当前方案 + 优先网关一致）。
    private func isCurrentGateway(_ kind: ProxyProfileKind, _ row: GatewayRow) -> Bool {
        guard kind == profile.kind else { return false }
        return controller.preferredGatewayHost == row.host
    }

    /// v57：点「刷新全部延迟」后按延迟从小到大排（测中/不通/未测排在后面）。
    private func sortedRowsByLatency(_ rows: [GatewayRow]) -> [GatewayRow] {
        func rank(_ host: String) -> Int {
            guard let value = controller.gatewayLatency[host] else { return 99_000 }
            if value >= 0 { return value }
            return value == -1 ? 90_000 : 95_000
        }
        return rows.sorted { rank($0.host) < rank($1.host) }
    }

    /// 一键清除缓存：日志、流量计数、临时导出文件。
    private func clearCache() async {
        await controller.clearCache()
        refreshTrafficLog()
        exportFile = nil
        exportStatus = "缓存已清除：日志、流量计数、临时文件都清空了"
        await controller.fetchCurrentIP()
    }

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

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { newValue in
                if !newValue { alertMessage = nil }
            }
        )
    }

    private var selfCheckAlertBinding: Binding<Bool> {
        Binding(
            get: { selfCheckAlert != nil },
            set: { newValue in
                if !newValue { selfCheckAlert = nil }
            }
        )
    }
}

/// v57：启动隧道后自检不通过时的弹窗文案 —— 先说是什么问题，再说怎么办。
enum SelfCheckAdvice {
    static func text(for result: String) -> String {
        if result.contains("用户态栈接管") {
            return "系统代理没被系统采纳，但请求已被隧道内的用户态栈接管，照样走网关、照样免流，效果一样，可以忽略这条提示。\n\n想消掉它：到「设置 → 通用 → VPN 与设备管理」确认本 App 的 VPN 配置已允许，然后断开、重开一次隧道。"
        }
        if result.contains("只以 IP 包进了隧道") {
            return "请求只以 IP 包进了隧道、没建成 TCP，说明这条流量是 UDP/QUIC。这类不过联通网关，不免流。\n\n怎么办：用普通 HTTPS 网页再试（App 的 HTTP/3、视频的 QUIC 免不了流，只能走 HTTP/2）。"
        }
        if result.contains("这次没观察到新连接") {
            // v82：自检已改成一次性会话，不再输出「完全绕过了隧道」那种结论；
            // 这里按系统代理状态分两档给建议：已设置=采样时差，未设置=代理没被收下。
            if result.contains("系统代理：未设置") {
                return "请求成功了，但隧道没接管这条流量：系统代理显示「未设置」，说明 App 下发的代理配置没有被系统收下。\n\n怎么办：①到「设置 → 通用 → VPN 与设备管理」允许本 App 的 VPN 配置；②关掉再打开「代理范围」里的「接管默认路由」；③断开重开隧道后重试。"
            }
            return "请求成功了，但这次没观察到新连接：系统代理已设置，多数是采样时差，免流不受影响。\n\n想确认：等 3 秒再点一次自检，或直接看「连接明细」里有没有 SESSION 行。"
        }
        if result.contains("请求失败") {
            return "请求失败，隧道没连上外网。\n\n怎么办：①确认当前是联通流量、不是 WiFi；②展开「免流出口」点「刷新全部延迟」，换一个延迟低的网关；③断开重开隧道再试。"
        }
        return "自检没有读到「系统代理已生效」。\n\n怎么办：断开重开隧道；仍不行就点「导出诊断日志」发回来。"
    }
}

/// 直接编辑与 `svpn.json` 同构的配置文本，保存前会做结构与取值校验。
struct ConfigEditorView: View {

    let title: String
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
            .navigationTitle(title)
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

    private var text: String { ConfigStore.rawJSON(for: profile) }

    private var summary: String {
        let gatewayCount = ConfigStore.loadGateway(profile)?.servers.count ?? 0
        let identity: String
        switch profile.kind {
        case .pan: identity = "hydownload.pan.wo.cn（@后缀）"
        case .fraud: identity = "\(profile.fraudSuffix)（@后缀）"
        case .baidu: identity = "Host 153.3.236.22:443 + X-T5-Auth（请求头）"
        }
        return [
            "方案：\(profile.title)",
            "配置文件：\(profile.kind.configFileName)",
            "免流身份：\(identity)",
            "网关：\(gatewayCount) 个",
            "直连名单：\(DirectAllowlist.domains(for: profile.kind).count) 条（本方案专用）"
        ].joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .navigationTitle("当前使用的配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导出") {
                        let url = FileManager.default.temporaryDirectory
                            .appendingPathComponent("\(profile.kind.configFileName)")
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


/// v66：App 内直接看当前日志，不用先导出。
struct LiveLogView: View {

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "日志还是空的（隧道还没产生流量）。" : text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("当前日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("刷新") { load() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .refreshable { load() }
            .onAppear { load() }
        }
    }

    private func load() {
        text = ProxyLog.recentLines(limit: 800).joined(separator: "\n")
    }
}

/// v77：计费异常日志查看器。日志落在 App Group 的 `billing-alerts/`，不随启动清日志消失。
struct BillingAlertLogView: View {
    struct LogFile: Identifiable {
        let id: String
        let text: String
    }

    @Environment(\.dismiss) private var dismiss
    @State private var files: [LogFile] = []

    var body: some View {
        NavigationStack {
            List {
                if files.isEmpty {
                    Text("还没有计费异常日志")
                        .foregroundStyle(.secondary)
                }
                ForEach(files) { file in
                    NavigationLink(file.id) {
                        ScrollView {
                            Text(file.text)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .navigationTitle(file.id)
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            .navigationTitle("计费异常日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .refreshable { load() }
            .onAppear { load() }
        }
    }

    private func load() {
        guard let base = ConfigStore.containerURL() else { return }
        let dir = base.appendingPathComponent("billing-alerts", isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        files = urls
            .filter { $0.pathExtension == "txt" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return LogFile(id: url.lastPathComponent, text: text)
            }
    }
}

/// v79：域名直连名单编辑器。
/// v88：名单按方案分三份（云盘 / 反诈 / 百度），顶部切换看哪一份；隧道只用当前方案那一份。
/// 名单存 App Group UserDefaults，扩展侧 2 秒刷新一次，改完不用重连隧道。
struct DirectAllowlistView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var kind: ProxyProfileKind = ProfileStore.load().kind
    @State private var rows: [String] = DirectAllowlist.rawDomains(for: ProfileStore.load().kind)
    @State private var input = ""
    @State private var hint: String?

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
