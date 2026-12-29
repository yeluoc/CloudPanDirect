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
    /// v92：首页四组入口各自进弹层（原来全平铺在首页，一屏放不下）。
    @State private var showingExits = false
    @State private var showingConfigSheet = false
    @State private var showingAdvanced = false
    @State private var showingDiagnostics = false
    /// v67：隧道内丢 QUIC（UDP 443）开关。存 App Group，扩展侧 2 秒刷新一次，拨完不用重开隧道。
    @AppStorage(TunnelConstants.dropQUICKey, store: UserDefaults(suiteName: AppGroup.identifier)) private var dropQUIC = false
    /// v84：每条网关并发上限（4–32，默认 16）。总容量 = 该值 × 网关数，扩展侧 2 秒跟随，不用重连。
    @AppStorage(TunnelConstants.gatewaySlotsKey, store: UserDefaults(suiteName: AppGroup.identifier)) private var gatewaySlotsPerHost = GatewaySlotPreference.defaultPerHost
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
    /// v94：自检结论不再弹窗，改成诊断卡里的一行内联提示（只有「隧道没连上」才填）。
    @State private var selfCheckNote: String?
    /// v92：外观（深色 / 浅色，默认深色），存 UserDefaults，改完立即生效。
    @AppStorage(AppearancePreference.key) private var appearanceRaw = AppearanceMode.dark.rawValue
    /// v90：当前方案的网关策略缓存 —— 避免每次 body 重绘都去读一次 App Group 的 JSON。
    @State private var activePolicy: GatewayPolicy? = ConfigStore.loadGateway()
    @Environment(\.colorScheme) private var colorScheme

    private var palette: AppPalette { AppPalette.resolve(colorScheme) }
    private var appearance: AppearanceMode {
        AppearanceMode(rawValue: appearanceRaw) ?? .dark
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    schemePicker
                    SchemeCard(ipText: controller.ipDisplayText,
                               isActive: controller.isActive,
                               appearanceIcon: appearance.iconName,
                               gatewayBytes: controller.liveGatewayBytes,
                               directBytes: controller.liveDirectBytes,
                               slotUsed: controller.diagnostics?.gatewaySlotUsed ?? 0,
                               slotLimit: controller.diagnostics?.gatewaySlotLimit ?? 0,
                               slotOverflow: controller.diagnostics?.gatewaySlotOverflow ?? 0,
                               palette: palette,
                               onToggleAppearance: { cycleAppearance() })
                    routingGroup
                    entriesGroup
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 26)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationBarHidden(true)
            .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
            .sheet(isPresented: $showingLiveLog) { LiveLogView { await controller.recentLogLines(limit: 800) } }
            .sheet(isPresented: $showingPreset) { PresetConfigView(profile: profile) }
            .sheet(isPresented: $showingEditor) {
                ConfigEditorView(
                    title: profileOf(editingKind).kind.configFileName,
                    initialText: ConfigStore.rawJSON(for: profileOf(editingKind)),
                    onSave: { text in
                        let result = controller.saveConfigText(text, for: profileOf(editingKind))
                        switch result {
                        case .success:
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
            .sheet(isPresented: $showingBillingLogs) { BillingAlertLogView() }
            .sheet(isPresented: $showingDirectAllowlist) { DirectAllowlistView(initialKind: profile.kind) }
            .sheet(isPresented: $showingExits) {
                panel("网关", isPresented: $showingExits) { exitsCard }
            }
            .sheet(isPresented: $showingConfigSheet) {
                panel("配置", isPresented: $showingConfigSheet) { configCard }
            }
            .sheet(isPresented: $showingAdvanced) {
                panel("高级", isPresented: $showingAdvanced) { advancedCard }
            }
            .sheet(isPresented: $showingDiagnostics) {
                panel("诊断", isPresented: $showingDiagnostics) {
                    diagnosticsCard
                    aboutCard
                    logCard
                }
            }
            .onChange(of: controller.errorMessage) { newValue in
                if let newValue {
                    alertMessage = newValue
                    controller.errorMessage = nil
                }
            }
            .task {
                // v102u：首次进入就把生效规则摘要算好，避免「0 条」一直挂到手动展开。
                refreshRules()
                var tick = 0
                while !Task.isCancelled {
                    tick += 1
                    // v99：只有展开着才拉日志，避免每 6 秒向扩展要 800 行。
                    if tick % 3 == 1, showingTrafficLog { await refreshTrafficLog() }
                    if tick % 3 == 0 { await controller.refreshDiagnostics() }
                    // v102w：IP 没查到时每 30 秒补查一次（隧道刚连上那一下经常查不到）。
                    if tick % 15 == 7, controller.isActive, controller.currentIP == nil {
                        await controller.fetchCurrentIP()
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            .task {
                await controller.fetchCurrentIP()
            }
            .preferredColorScheme(appearance.colorScheme)
        }
    }

    /// v92：弹层外壳 —— 统一的标题栏 + 「完成」按钮，内容沿用原来的功能区卡片，逻辑一处不改。
    private func panel<Content: View>(_ title: String,
                                      isPresented: Binding<Bool>,
                                      @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    content()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { isPresented.wrappedValue = false }
                }
            }
        }
    }

    // MARK: - v92 首页分组

    /// 规则与名单：规则在行内展开（保持原来的 summaryLines 口径），名单进独立页。
    private var routingGroup: some View {
        HomeGroup(palette: palette) {
            HomeRow(icon: "list.bullet.rectangle.portrait",
                    title: "生效规则",
                    subtitle: "\(ruleLines.count) 条 · 随方案变化",
                    chevron: showingRules ? .up : .down,
                    palette: palette) {
                showingRules.toggle()
                if showingRules { refreshRules() }
            }
            if showingRules {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(ruleLines, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.subText)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            HomeRowDivider(palette: palette)
            HomeRow(icon: "checklist",
                    title: "域名直连名单",
                    subtitle: "\(shortName(profile.kind)) \(DirectAllowlist.domains(for: profile.kind).count) 条 · 三份独立，403 自动收录",
                    palette: palette) { showingDirectAllowlist = true }
        }
    }

    /// 四组功能入口：出口 / 配置 / 高级 / 诊断，各进一个弹层。
    private var entriesGroup: some View {
        HomeGroup(palette: palette) {
            HomeRow(icon: "arrow.triangle.branch",
                    title: "网关",
                    subtitle: "\(currentGatewayIP) · \(exitCount) 个网关按顺序尝试",
                    palette: palette) { showingExits = true }
            HomeRowDivider(palette: palette)
            HomeRow(icon: "doc.on.doc",
                    title: "配置",
                    subtitle: "云盘 / 反诈 / 百度 三份独立",
                    palette: palette) { showingConfigSheet = true }
            HomeRowDivider(palette: palette)
            HomeRow(icon: "slider.horizontal.3",
                    title: "高级",
                    subtitle: "QUIC 丢弃 · 并发 \(gatewaySlotsPerHost) · 代理范围",
                    palette: palette) { showingAdvanced = true }
            HomeRowDivider(palette: palette)
            HomeRow(icon: "waveform.path.ecg",
                    title: "诊断",
                    subtitle: selfCheckStateText,
                    palette: palette) { showingDiagnostics = true }
        }
    }

    /// 当前方案的网关（优先用户选的，其次策略里的第一条）。
    private var primaryGatewayHost: String {
        if let host = controller.preferredGatewayHost, !host.isEmpty { return host }
        return activePolicy?.servers.first?.host ?? "—"
    }

    private var exitCount: Int { activePolicy?.servers.count ?? 0 }

    /// v94：优先用扩展回报的「当前实际在用网关 IP」，没有就退回首选网关。
    private var currentGatewayIP: String {
        if let host = controller.diagnostics?.activeGatewayHost, !host.isEmpty { return host }
        return primaryGatewayHost
    }

    // MARK: - 顶部

    /// v96：标题只留「直连免流」并居中；「云盘 · 未连接 · 代理 …」那行与右上角状态/外观都删了，
    /// 状态与深浅色切换收进方案卡右上角。
    private var header: some View {
        Text("直连免流")
            .font(.system(size: 25, weight: .bold))
            .foregroundStyle(palette.text)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 2)
    }

    /// v92：点一次换一种外观（只有深色 / 浅色，默认深色）。
    private func cycleAppearance() {
        appearanceRaw = appearance.toggled.rawValue
    }

    private var schemePicker: some View {
        Picker("方案", selection: Binding(get: { profile.kind }, set: { selectScheme($0) })) {
            Text("云盘").tag(ProxyProfileKind.pan)
            Text("反诈").tag(ProxyProfileKind.fraud)
            Text("百度").tag(ProxyProfileKind.baidu)
        }
        .pickerStyle(.segmented)
    }

    /// 底部常驻操作条：状态 + 启停。和方案卡分开，避免同屏两个动作区。
    private var actionBar: some View {
        HStack(spacing: 12) {
            // v94：IP 挪到方案卡右上角；这里只留状态，开始免流后「隧道已生效」四个字变绿。
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.isActive ? "隧道已生效" : "点右侧按钮开始免流")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(controller.isActive ? palette.accent : palette.text)
                Text(controller.isActive
                     ? "系统代理已采纳 · 接管默认路由"
                     : "会先测这套出口的延迟")
                    .font(.caption2)
                    .foregroundStyle(palette.subText)
            }
            Spacer(minLength: 8)
            Button { toggleScheme() } label: {
                HStack(spacing: 6) {
                    if controller.isBusy {
                        ProgressView().scaleEffect(0.7)
                    }
                    Text(controller.isActive ? "停止" : "开始免流")
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(Capsule().fill(controller.isActive ? palette.warn.opacity(0.18) : palette.accent))
                .foregroundStyle(controller.isActive ? palette.warn : Color.black.opacity(0.82))
            }
            .buttonStyle(.plain)
            .disabled(controller.isBusy)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(palette.stroke, lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - 各功能区

    private var exitsCard: some View {
        CardContainer(palette: palette, title: "网关") {
            gatewaySection(.pan, isExpanded: $showingPanGateway, rows: $panRows)
            Divider().overlay(palette.stroke)
            gatewaySection(.fraud, isExpanded: $showingFraudGateway, rows: $fraudRows)
            Divider().overlay(palette.stroke)
            gatewaySection(.baidu, isExpanded: $showingBaiduGateway, rows: $baiduRows)
        }
    }

    private var configCard: some View {
        CardContainer(palette: palette, title: "配置") {
            ForEach(ProxyProfileKind.allCases, id: \.rawValue) { kind in
                EntryRow(icon: kind == .pan ? "internaldrive" : (kind == .fraud ? "shield.lefthalf.filled" : "b.circle"),
                         title: "编辑" + kind.title + "配置",
                         subtitle: kind.configFileName,
                         value: controller.isActive && profile.kind == kind ? "使用中" : nil,
                         palette: palette) {
                    editingKind = kind
                    showingEditor = true
                }
            }
            Divider().overlay(palette.stroke)
            EntryRow(icon: "doc.text", title: "当前使用的配置", subtitle: "查看 JSON 原文与导出",
                     palette: palette) { showingPreset = true }
        }
    }

    private var advancedCard: some View {
        CardContainer(palette: palette, title: "高级") {
            Toggle(isOn: $dropQUIC) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("丢弃 QUIC（UDP 443）")
                        .font(.callout)
                        .foregroundStyle(palette.text)
                    Text("丢掉后 App 退回 TCP 走网关，视频更容易播且照样免流；语音/视频通话可能受影响。")
                        .font(.caption2)
                        .foregroundStyle(palette.subText)
                }
            }
            Divider().overlay(palette.stroke)
            Stepper(value: $gatewaySlotsPerHost,
                    in: GatewaySlotPreference.minimum...GatewaySlotPreference.maximum,
                    step: 2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("每条网关并发 \(gatewaySlotsPerHost) 条")
                        .font(.callout)
                        .foregroundStyle(palette.text)
                    Text("总容量 \(gatewaySlotsPerHost * max(1, activePolicy?.servers.count ?? 1)) 条；改完 2 秒生效，不用重连。")
                        .font(.caption2)
                        .foregroundStyle(palette.subText)
                }
            }
            Divider().overlay(palette.stroke)
            Toggle(isOn: $controller.billingGuardEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("计费守护")
                        .font(.callout)
                        .foregroundStyle(palette.text)
                    Text("计费流量每跨过一次阈值：通知 + 存异常日志 + 自动重启隧道，30 分钟只触发一次。")
                        .font(.caption2)
                        .foregroundStyle(palette.subText)
                }
            }
            Stepper("阈值 \(controller.billingThresholdMB) MB",
                    value: $controller.billingThresholdMB,
                    in: 20...2000,
                    step: 20)
                .font(.caption)
            EntryRow(icon: "doc.text.magnifyingglass", title: "查看计费异常日志",
                     palette: palette) { showingBillingLogs = true }
            Divider().overlay(palette.stroke)
            Toggle("全部站点走免流网关", isOn: Binding(
                get: { controller.scope == .all },
                set: { newValue in Task { await controller.applyScope(newValue ? .all : .matched) } }
            ))
            .font(.callout)
            .disabled(controller.isBusy)
            Toggle("接管默认路由（关掉后其它 App 恢复正常）", isOn: Binding(
                get: { controller.takeOverRoute },
                set: { newValue in Task { await controller.applyRouteTakeover(newValue) } }
            ))
            .font(.callout)
            .disabled(controller.isBusy)
            Text(controller.scope == .all
                 ? "全部站点：每台 App 的 HTTP/HTTPS 先经本地代理，再转给联通网关；网关连不上自动回退直连。"
                 : "仅规则域名：只有规则点名的域名交给网关，其余由代理直连。")
                .font(.caption2)
                .foregroundStyle(palette.subText)
            Text(controller.takeOverRoute
                 ? "接管路由：网页走本地代理并逐条记日志；代价是进隧道的 UDP / 私有协议会被丢（离线下载、游戏、语音）。"
                 : "不接管路由：腾讯视频下载、游戏、语音都正常；但系统代理不生效，网页也不走代理。")
                .font(.caption2)
                .foregroundStyle(palette.subText)
        }
    }

    private var diagnosticsCard: some View {
        CardContainer(palette: palette, title: "诊断") {
            if let alertText = controller.billingAlert {
                VStack(alignment: .leading, spacing: 4) {
                    Text("计费异常")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.warn)
                    Text(alertText)
                        .font(.caption2)
                        .foregroundStyle(palette.subText)
                        .textSelection(.enabled)
                    Button("清除") { controller.clearBillingAlert() }
                        .font(.caption2)
                }
                Divider().overlay(palette.stroke)
            }
            Button("自检：请求是否走了代理") {
                Task { await controller.runSelfTest() }
            }
            .font(.callout)
            if let text = controller.selfTestText {
                Text(text)
                    .font(.caption2)
                    .foregroundStyle(palette.subText)
                    .textSelection(.enabled)
                if !text.hasPrefix("系统代理已生效") {
                    Text(SelfCheckAdvice.text(for: text))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.warn)
                        .textSelection(.enabled)
                }
            }
            if let note = selfCheckNote {
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.warn)
                    .textSelection(.enabled)
            }
            if let d = controller.diagnostics {
                Button {
                    showingDiagDetail.toggle()
                } label: {
                    HStack {
                        Text("运行诊断（App Group / 扩展 / 路由 / 计数）")
                            .font(.caption)
                            .foregroundStyle(palette.subText)
                        Spacer()
                        Image(systemName: showingDiagDetail ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(palette.subText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showingDiagDetail {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("App Group：\(controller.appGroupAvailable ? "可用" : "不可用")")
                        Text("App Group 明细：\(AppGroup.diagnosticText)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.subText)
                            .textSelection(.enabled)
                        Text("扩展运行：\(d.running ? "是" : "否")")
                        Text("网络设置下发：\(d.settingsApplied ? "成功" : "未完成")")
                        Text("代理范围：\(d.scopeText)")
                        Text("免流出口：\(d.gatewayText)")
                        Text("网关探测：\(d.gatewayProbe ?? "未测")")
                        Text("网关出口：\(d.gatewayExits ?? "未测")")
                        Text("网关并发：\(d.gatewaySlot ?? "未测")")
                        Text("流量细项：\(d.trafficBreakdownText)")
                        Text("当前网关：\(d.activeGatewayText)")
                        Text("代理地址：\(d.listenHost):\(d.listenPort)")
                        Text("系统代理：\(controller.systemProxyText ?? "读取中…")")
                        Text("接管默认路由：\(d.fullTunnel ? "是" : "否")")
                        Text("隧道内网页 SYN：\(d.webSynLeaked ?? 0)（正常应为 0）")
                        Text("隧道内 UDP 包：\(d.udpPackets ?? 0)")
                        Text("用户态栈：TCP \(d.usTcp ?? 0) / UDP \(d.usUdp ?? 0) / 丢弃 \(d.usDropped ?? 0)")
                        Text("用户态栈免流：成功 \(d.usGwTcp ?? 0) / 失败 \(d.usGwFail ?? 0) / 直连 \(d.usDirect ?? 0)")
                        Text("UDP 积压丢弃：\(d.udpPendingDropped ?? 0)（语音卡顿时看这项）")
                        Text("扩展出网：\(d.extProbe ?? "未测")")
                        Text("已绑定监听：\(d.boundHostsText)")
                        Text("改写域名：\(d.matchHostsText)")
                        Text("代理连接数：\(d.proxyConnections)")
                        if !d.lastError.isEmpty {
                            Text("\(d.running ? "最近错误" : "扩展响应")：\(d.lastError)")
                        }
                        if let log = d.recentLog, !log.isEmpty {
                            Button {
                                showingExtLog.toggle()
                            } label: {
                                HStack {
                                    Text("扩展日志（最近 \(log.count) 条）")
                                    Spacer()
                                    Image(systemName: showingExtLog ? "chevron.up" : "chevron.down")
                                }
                                .font(.caption2)
                                .foregroundStyle(palette.subText)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if showingExtLog {
                                ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.subText)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(palette.subText)
                    .textSelection(.enabled)
                }
            } else {
                Text(controller.diagnosticsNote ?? controller.diagnosticHint)
                    .font(.caption2)
                    .foregroundStyle(palette.subText)
            }
            Divider().overlay(palette.stroke)
            if controller.currentIP == nil, let note = controller.currentIPNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(palette.subText)
            }
            EntryRow(icon: "square.and.arrow.up", title: "导出诊断日志",
                     subtitle: "纯文本：状态 + 按域名汇总 + 最近 300 条 + 扩展日志",
                     palette: palette) { Task { await exportLogs() } }
            EntryRow(icon: "doc.text.magnifyingglass", title: "查看当前日志",
                     palette: palette) { showingLiveLog = true }
            if let exportStatus {
                Text(exportStatus).font(.caption2).foregroundStyle(palette.subText)
            }
            // v98：按用户要求改成绿色，和「自检」这类可点动作区分开。
            Button("一键清除缓存") { Task { await clearCache() } }
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accent)
        }
    }

    private var aboutCard: some View {
        CardContainer(palette: palette, title: "使用说明") {
            Text("流量三栏里的数字只算这条隧道真正转发的字节（上下行都算），断开后归零。")
                .font(.caption2)
                .foregroundStyle(palette.subText)
            Text("隧道会接管默认路由并下发系统代理，HTTP/HTTPS 全部经本地代理转发：命中规则的走联通网关，没命中的直连；UDP 与非 HTTP 的 TCP 不在代理范围内会被丢掉，这是系统级代理方案的固有代价。若扩展发现网页 SYN 泄漏且代理零连接，会自动回退为不接管路由，保证设备仍能上网。首次使用需在系统设置里允许 VPN 配置。")
                .font(.caption2)
                .foregroundStyle(palette.subText)
        }
    }

    private var logCard: some View {
        CardContainer(palette: palette, title: controller.scope == .all ? "全局代理日志" : "代理日志") {
            HStack(spacing: 14) {
                // v99：刷新 / 清空放左边，展开箭头单独靠右并放大点击区，避免点「清空」误触展开。
                Button("刷新") { Task { await refreshTrafficLog() } }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                Button("清空") {
                    // v101：走 controller.clearLog()，本地文件与扩展内存缓冲一起清。
                    Task {
                        await controller.clearLog()
                        await refreshTrafficLog()
                    }
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                Text(showingTrafficLog ? "最近 \(trafficLines.count) 条 · 收起" : "最近 \(trafficLines.count) 条 · 展开")
                    .font(.caption2)
                    .foregroundStyle(palette.subText)
                Spacer(minLength: 8)
                Button { showingTrafficLog.toggle() } label: {
                    Image(systemName: showingTrafficLog ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.subText)
                        .frame(width: 34, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showingTrafficLog ? "收起代理日志" : "展开代理日志")
            }
            if showingTrafficLog {
                if trafficLines.isEmpty {
                    Text(controller.scope == .all
                         ? "还没有流量经过。用 Safari 随便开个网页，这里会逐条出现。"
                         : "当前只代理规则域名。打开「全部站点走免流网关」后，整机流量才会逐条记在这里。")
                        .font(.caption2)
                        .foregroundStyle(palette.subText)
                } else {
                    ForEach(trafficLines, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.subText)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    /// 从日志里挑出 TRAFFIC 行，转成「时间 目标 → 出口」。
    /// v99：日志来源改成 controller.recentLogLines —— 扩展日志优先，App Group 不可写时也能拿到。
    private func refreshTrafficLog() async {
        let lines = await controller.recentLogLines(limit: 800)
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
        // v102u：带上当前的反诈 A/B 后缀；旧实现只传 fraudVariant，保存配置/网关时会把自定义后缀丢掉。
        ProxyProfile(kind: kind,
                     fraudVariant: fraudVariant,
                     fraudSuffixA: profile.fraudSuffixA,
                     fraudSuffixB: profile.fraudSuffixB)
    }

    /// v88：按「当前方案」取配置与网关，重建生效规则摘要。
    /// 切方案、展开面板、改完配置/后缀/网关都会调它 —— 面板因此会跟着变，不再一直显示启动隧道时的旧规则。
    private func refreshRules() {
        let current = profile
        let policy = ConfigStore.loadGateway(current)
        activePolicy = policy
        ruleLines = RuleEngine.summaryLines(config: ConfigStore.load(profile: current))
    }

    /// v90：方案卡上的启停按钮（等价于原来那条 Toggle）。
    private func toggleScheme() {
        if controller.isActive {
            controller.stop()
        } else {
            Task { await enableTunnel(profile.kind) }
        }
    }

    /// v90：顶部方案分段切换。没开隧道时只换方案；已开隧道则走 `enableTunnel` 重启
    /// （复用「停旧隧道 → 保存方案 → 重载 → 选最快网关 → 启动」这一条路径，不再自己抄一遍 stop/start）。
    private func selectScheme(_ kind: ProxyProfileKind) {
        guard kind != profile.kind else { return }
        if controller.isActive {
            Task { await enableTunnel(kind) }
            return
        }
        var next = profile
        next.kind = kind
        controller.setActiveProfile(next)
        profile = next
        refreshRules()
        controller.reloadConfig()
        controller.reloadGatewayPolicy()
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
        controller.setActiveProfile(next)
        profile = next
        controller.reloadConfig()
        controller.reloadGatewayPolicy()
        // v59：开隧道前先刷新这套出口的延迟，挑最低的那个网关再启动。
        await pickFastestGateway(kind)
        await controller.start()
        // v58：等隧道真正连上再自检（start() 返回时通常还在 connecting），连不上也要给提示。
        if await waitForTunnelActive() {
            selfCheckNote = nil
            await runLaunchSelfCheck()
        } else {
            selfCheckNote = "隧道一直没连上（系统没报告「已连接」），这次没有自检。怎么办：①确认是联通流量、不是 WiFi；②到「设置 → 通用 → VPN 与设备管理」允许本 App 的 VPN 配置；③断开重开一次；④仍不行就在「网关」里刷新延迟换一个。"
        }
        await controller.fetchCurrentIP()
    }

    /// v59：开隧道前先把这套方案的网关全部测一遍，挑延迟最低的那条用。
    /// v95：选中的出口同时随 providerConfiguration 下发，App Group 写不进去也照样生效。
    private func pickFastestGateway(_ kind: ProxyProfileKind) async {
        let rows = gatewayRows(kind)
        let endpoints = rows.compactMap { $0.endpoint }
        guard !endpoints.isEmpty else { return }
        gatewaySaveNote = "开隧道前先测这套出口的延迟（\(endpoints.count) 个）…"
        // v100（评审 MAJOR）：改成串行。`measureAllGateways` 的注释写明「串行，免得并发抢同一条
        // 蜂窝链路把数字测飘」，这里原来是 TaskGroup 并发，6 条网关一起探测会测歪，选出的「最快」不可信。
        for endpoint in endpoints {
            await controller.measureGateway(host: endpoint.host, port: endpoint.port, kind: kind)
        }
        let best = rows
            .compactMap { row -> (row: GatewayRow, ms: Int)? in
                guard let ms = controller.gatewayLatency[row.key], ms >= 0 else { return nil }
                return (row, ms)
            }
            .min(by: { $0.ms < $1.ms })
        if let best, let endpoint = best.row.endpoint {
            switch controller.setPreferredGateway(endpoint, for: profileOf(kind)) {
            case .persisted:
                gatewaySaveNote = "已按最快网关 \(best.row.host)（\(best.ms)ms）开始，并已写盘"
            case .memoryOnly:
                gatewaySaveNote = "已按最快网关 \(best.row.host)（\(best.ms)ms）开始（App Group 不可写，本次运行有效）"
            case .failed(let error):
                gatewaySaveNote = "最快是 \(best.row.host)（\(best.ms)ms），写入失败：\(error)"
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
        // v94：启动自检只跑、不弹；结论和处置建议都在「诊断」卡里内联显示。
        await controller.runSelfTest()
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
        controller.setActiveProfile(next)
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
        controller.setActiveProfile(next)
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

    /// v96：一键换回内置预设的网关列表（只改界面里的 rows，点「保存网关列表」才落盘 / 生效）。
    private func restoreDefaultGateways(_ kind: ProxyProfileKind) {
        let restored = GatewayRow.rows(from: profileOf(kind).defaultPolicy)
        switch kind {
        case .pan: panRows = restored
        case .fraud: fraudRows = restored
        case .baidu: baiduRows = restored
        }
        gatewaySaveNote = "已恢复自带的 \(restored.count) 个网关，点「保存网关列表」生效"
    }

    private func useGateway(_ kind: ProxyProfileKind, _ row: GatewayRow) {
        guard let endpoint = row.endpoint else {
            gatewaySaveNote = "地址或端口不合法，先改好再用"
            return
        }
        switch controller.setPreferredGateway(endpoint, for: profileOf(kind)) {
        case .persisted:
            gatewaySaveNote = "已把「\(endpoint.name)」设为\(shortName(kind))的优先网关，重连隧道后生效"
        case .memoryOnly:
            gatewaySaveNote = "已把「\(endpoint.name)」设为优先网关（App Group 不可写，本次运行有效）"
        case .failed(let error):
            gatewaySaveNote = error
        }
    }

    private func gatewayLatencyText(_ kind: ProxyProfileKind, _ row: GatewayRow) -> String {
        let star = isCurrentGateway(kind, row) ? "★ " : ""
        guard let value = controller.gatewayLatency[row.key] else { return star + "延迟 未测" }
        switch value {
        case -1: return star + "延迟 测中…"
        case -2: return star + "延迟 不通"
        default: return star + "延迟 \(value)ms"
        }
    }

    private func gatewayLatencyColor(_ row: GatewayRow) -> Color {
        guard let value = controller.gatewayLatency[row.key] else { return Color.secondary }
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
            gatewaySaveNote = "已保存 \(servers.count) 个\(shortName(kind))网关 · \(controller.gatewayPersistNote)"
            refreshRules()
        }
    }

    @ViewBuilder
    private func gatewaySection(_ kind: ProxyProfileKind,
                                isExpanded: Binding<Bool>,
                                rows: Binding<[GatewayRow]>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    isExpanded.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text("网关（\(kind == .pan ? "云盘直连" : (kind == .fraud ? "反诈直连" : "百度直连"))）")
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
                if isExpanded.wrappedValue {
                    Button("刷新本卡延迟") {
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
                        // v95：网关探测到 403 就给个红标，一眼看出这条出口被网关拒了。
                        if controller.gatewayStatus[row.key] == 403 {
                            Text("403")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.red.opacity(0.85)))
                        }
                        // v58：正在使用的网关点一个绿点（v95 改按扩展回报的实际出口判断）。
                        Circle()
                            .fill(isCurrentGateway(kind, row) ? Color.green : Color.clear)
                            .frame(width: 9, height: 9)
                            .overlay(
                                Circle().stroke(Color.secondary.opacity(0.35), lineWidth: 0.5)
                            )
                            .padding(.horizontal, 2)
                        Button {
                            removeGateway(kind, row)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                        .accessibilityLabel("删除网关 \(row.host)")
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
                Button("恢复自带默认") {
                    restoreDefaultGateways(kind)
                }
                .font(.caption)
                .buttonStyle(.borderless)
                Button("保存网关列表") {
                    saveGatewayRows(kind, rows.wrappedValue)
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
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
        let active = controller.diagnostics?.activeGatewayHost ?? ""
        if !active.isEmpty { return active == row.host }
        return controller.preferredGatewayHost == row.host
    }

    /// 自检状态：不弹窗了，就用「诊断」这一行把结论带出来。
    private var selfCheckStateText: String {
        if let text = controller.selfTestText, !text.hasPrefix("系统代理已生效") {
            return "自检未通过 · 点开看原因"
        }
        if selfCheckNote != nil { return "自检没跑 · 隧道没连上" }
        return "自检 · 计数 · 导出日志"
    }

    /// v57：点「刷新本卡延迟」后按延迟从小到大排（测中/不通/未测排在后面）。
    private func sortedRowsByLatency(_ rows: [GatewayRow]) -> [GatewayRow] {
        func rank(_ row: GatewayRow) -> Int {
            guard let value = controller.gatewayLatency[row.key] else { return 99_000 }
            if value >= 0 { return value }
            return value == -1 ? 90_000 : 95_000
        }
        return rows.sorted { rank($0) < rank($1) }
    }

    /// 一键清除缓存：日志、流量计数、临时导出文件。
    private func clearCache() async {
        await controller.clearCache()
        await refreshTrafficLog()
        exportFile = nil
        exportStatus = "已清除：代理日志、流量计数、临时导出文件"
        // v93：清完弹一下，不然只在页脚留一行字很容易看不出到底清没清。
        alertMessage = exportStatus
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

}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
