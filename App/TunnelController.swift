import CFNetwork
import Foundation
import UserNotifications
import Network
import NetworkExtension
import UIKit

/// App 侧对隧道的控制：安装/更新 VPN 配置、启动与停止、观察连接状态。
@MainActor
final class TunnelController: ObservableObject {

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var config: ProxyConfig
    /// v99：界面当前方案的权威副本。App Group 写不进去时 `ProfileStore.load()` 会退回云盘默认值，
    /// 全 App 再拿它判断「现在用哪套方案」就会把反诈/百度也当成云盘 —— 这里不再依赖落盘结果。
    private(set) var activeProfile: ProxyProfile
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published private(set) var diagnostics: TunnelDiagnostics?
    /// v85：读诊断失败的真实原因（界面直接显示，不再永远停在「正在读隧道计数」）。
    @Published private(set) var diagnosticsNote: String?
    @Published private(set) var scope: ProxyScope = ProxyScopePreference.current
    @Published private(set) var gatewayEnabled: Bool = GatewayPreference.enabled
    @Published private(set) var proxyAddressMode: ProxyAddressMode = ProxyAddressModePreference.current
    /// 是否接管默认路由。关掉后腾讯视频离线下载、游戏、语音都恢复正常，但系统代理不生效。
    @Published private(set) var takeOverRoute: Bool = RoutePreference.current
    @Published private(set) var selfTestText: String?
    /// 系统代理设置（App 侧读 CFNetwork）：显示成 `198.18.0.1:7078` 说明系统收下了，显示「未设置」就是没生效。
    @Published private(set) var systemProxyText: String?
    /// 本次流量的实时字节（来自扩展的 `traffic` 指令，每秒刷新，不依赖「刷新诊断」）。
    @Published private(set) var liveGatewayBytes = 0
    @Published private(set) var liveDirectBytes = 0
    /// 出口 IP（打开页面自动查一次，清缓存后再查）。
    @Published private(set) var currentIP: String?
    @Published private(set) var currentIPNote: String?
    /// 每个网关的延迟（键是 host）：nil=没测过，-1=正在测，-2=不通，>=0 毫秒。
    @Published private(set) var gatewayLatency: [String: Int] = [:]
    /// 手动指定的优先网关 host：点「用这个」后写进 App Group，重连隧道生效。
    @Published private(set) var preferredGatewayHost: String? = (ConfigStore.loadGateway() ?? .cloudPanDirect).preferredHost
    private var trafficTimer: Timer?
    private var trafficPolling = false

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    /// v95：本次要用的出口（测完延迟挑最低那条），随 providerConfiguration 下发，不依赖落盘。
    /// v96：按方案分开存，切方案时只清自己那份，不会把 A 的出口带到 B。
    private var pendingGatewayHosts: [ProxyProfileKind: String] = [:]
    /// v95：App Group 写不进去时的内存兜底，本次运行照常生效。
    private var memoryGateway: [ProxyProfileKind: GatewayPolicy] = [:]
    /// v95：每条网关最近一次探测的 HTTP 状态码（403 这类），网关列表里显示标记。
    @Published private(set) var gatewayStatus: [String: Int] = [:]
    /// v103：同 bundle 的 VPN 配置条数。换签名 / 重装后常残留旧条目，界面要能看见。
    @Published private(set) var vpnProfileCount = 0
    /// v92：同一时刻只跑一个「读配置 / 建配置」任务。原来 init 的 refresh 和用户点「开始」
    /// 可能并发进 loadOrCreateManager，两边都判「没有」，于是各建一条 —— 系统设置里就出现两个 VPN 配置。
    private var managerTask: Task<NETunnelProviderManager, Error>?

    init() {
        activeProfile = ProfileStore.load()
        config = ConfigStore.load(profile: activeProfile)
        gatewayEnabled = GatewayPreference.enabled
        proxyAddressMode = ProxyAddressModePreference.current
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { [weak self] in
                self?.refreshStatus()
            }
        }
        Task { await refresh() }
    }

    var isActive: Bool {
        switch status {
        case .connected, .connecting, .reasserting:
            return true
        default:
            return false
        }
    }

    var statusText: String {
        switch status {
        case .invalid: return "未安装配置"
        case .disconnected: return "已断开"
        case .connecting: return "正在连接"
        case .connected: return "已连接"
        case .reasserting: return "正在重连"
        case .disconnecting: return "正在断开"
        @unknown default: return "未知状态"
        }
    }

    func refresh() async {
        do {
            let manager = try await loadOrCreateManager()
            self.manager = manager
            refreshStatus()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func start() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let manager = try await loadOrCreateManager()
            manager.isEnabled = true
            // v80：每次连接前刷新下发内容，配置改过、方案切过都能即时带进扩展。
            if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                proto.providerConfiguration = providerConfiguration(scope: scope)
                manager.protocolConfiguration = proto
            }
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            self.manager = manager
            do {
                try manager.connection.startVPNTunnel()
            } catch {
                // v103（评审 MAJOR）：换签名 / 重装后系统里常残留旧 VPN 配置，选中的那条可能指向
                // 已经不存在的扩展，startVPNTunnel 直接抛 configurationInvalid / stale。
                // 原来是「点了开始，界面什么都不发生，诊断与日志全空」。这里删掉重建一次再启。
                ProxyLog.error("启动隧道失败：\(error.localizedDescription)，删掉这条 VPN 配置后重建重试")
                try? await manager.removeFromPreferences()
                self.manager = nil
                let rebuilt = try await loadOrCreateManager()
                self.manager = rebuilt
                try rebuilt.connection.startVPNTunnel()
            }
            refreshStatus()
            // v64：每次启动隧道后自动清一次日志与流量计数，导出的诊断只含本次会话，
            // 不用再手动「一键清除缓存」。等 1.2 秒让扩展就绪，否则 resetTraffic 会打空。
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await self?.autoClearOnStart()
            }
        } catch {
            errorMessage = describe(error)
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        refreshStatus()
    }

    /// 保存配置文本；成功后同步刷新界面上的规则摘要。
    @discardableResult
    func saveConfigText(_ text: String, for profile: ProxyProfile? = nil) -> Result<ProxyConfig, ConfigError> {
        let target = profile ?? activeProfile
        let result = ConfigStore.saveRawJSON(text, for: target)
        if case .success(let updated) = result, activeProfile.kind == target.kind {
            config = updated
        }
        return result
    }

    func reloadConfig() {
        config = ConfigStore.load(profile: activeProfile)
    }

    /// v99：切方案唯一入口。内存镜像先更新，再尽量落盘；落盘失败也不影响本次运行。
    func setActiveProfile(_ profile: ProxyProfile) {
        activeProfile = profile
        if !ProfileStore.save(profile) {
            ProxyLog.info("当前方案未写盘（App Group 不可用），改为随 providerConfiguration 下发：\(profile.kind.title)")
        }
        reloadConfig()
    }

    /// v106：上一次 provider 消息失败的真实原因（超时 / 发送失败）。
    private var lastProviderMessageError: String?
    /// v106：自动重建节流。原来是一次性开关，用户点过手动重建后就不再自动救，
    /// 改成 60 秒窗口：同一个问题最多每分钟重建一次，既不会反复断网，也不会一次失手就再不尝试。
    private var lastAutoRebuildAt = Date.distantPast
    private var canAutoRebuild: Bool { Date().timeIntervalSince(lastAutoRebuildAt) > 60 }

    /// v104：把本 App 的 VPN 配置全部删掉重建。换签名后旧配置会「连接成功但扩展不存在」，
    /// 只能靠这一步重置。返回给人看的文案。
    @discardableResult
    func rebuildVPNConfiguration(restart: Bool = false) async -> String {
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            let mine = all.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                    == TunnelConstants.providerBundleIdentifier
            }
            if isActive {
                manager?.connection.stopVPNTunnel()
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            for old in mine {
                old.isEnabled = false
                try? await old.saveToPreferences()
                try? await old.removeFromPreferences()
            }
            manager = nil
            lastAutoRebuildAt = Date()
            let fresh = try await loadOrCreateManager()
            manager = fresh
            if restart {
                try fresh.connection.startVPNTunnel()
                refreshStatus()
                await refreshDiagnostics()
                return "已删除 \(mine.count) 条旧 VPN 配置并重建，正在重新连接；等 3 秒再看诊断"
            }
            refreshStatus()
            // v105：重建后立刻重读一次，别让界面停在上一次的兜底数据上（看着像没修好）。
            await refreshDiagnostics()
            return "已删除 \(mine.count) 条旧 VPN 配置并重建，回首页点「开始免流」"
        } catch {
            return "重建 VPN 配置失败：\(error.localizedDescription)"
        }
    }

    /// v103：诊断页用 —— 系统里同 bundle 的 VPN 配置有几条。
    private func refreshProfileCount() async {
        let all = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        vpnProfileCount = all.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == TunnelConstants.providerBundleIdentifier
        }.count
    }

    func refreshStatus() {
        status = manager?.connection.status ?? .invalid
        if isActive {
            if trafficTimer == nil { startTrafficPolling() }
        } else {
            stopTrafficPolling()
            clearLocalCounters()
        }
    }

    // MARK: - 实时流量曲线

    func startTrafficPolling() {
        trafficTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.pollTraffic() }
        }
        RunLoop.main.add(timer, forMode: .common)
        trafficTimer = timer
    }

    func stopTrafficPolling() {
        trafficTimer?.invalidate()
        trafficTimer = nil
    }

    /// v93：不再显示网速（三栏改成免流 / 计费 / 并发），采样只留累计字节，断开时清零。
    /// v94：改名 clearLocalCounters，避免和扩展侧的 resetTraffic() 混淆。
    private func clearLocalCounters() {
        liveGatewayBytes = 0
        liveDirectBytes = 0
    }

    /// 每秒向扩展要一次累计字节，用相邻两次的差值算速率。
    func pollTraffic() async {
        guard isActive, !trafficPolling,
              let session = manager?.connection as? NETunnelProviderSession else { return }
        trafficPolling = true
        defer { trafficPolling = false }
        // v85：同样加 2 秒超时，扩展不回包时不至于让 trafficPolling 永远为 true。
        let data = await providerMessage(session, "traffic", timeout: 2)
        guard let data,
              let payload = try? JSONDecoder().decode(TrafficPayload.self, from: data) else { return }
        liveGatewayBytes = payload.gateway
        liveDirectBytes = payload.direct
        checkBillingGuard(direct: payload.direct)
        maybeAutoHarvestAllowlist()
    }

    private func loadOrCreateManager() async throws -> NETunnelProviderManager {
        if let task = managerTask { return try await task.value }
        let task = Task { @MainActor [self] in try await makeOrLoadManager() }
        managerTask = task
        defer { managerTask = nil }
        return try await task.value
    }

    /// v92：读已有配置；同 bundle 有多条时留一条、其余删掉。
    /// 重装 / 换签名会留下旧条目，系统「设置 → VPN」里就会看到两个配置。
    private func makeOrLoadManager() async throws -> NETunnelProviderManager {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let mine = managers.filter { manager in
            (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == TunnelConstants.providerBundleIdentifier
        }
        // v103：优先选「本版本创建过」的条目 —— providerConfiguration 里带 profileText 的才是。
        // 换签名 / 重装留下的旧条目没有这个键，选中它就会去启动一个不存在的扩展。
        let fromThisBuild = mine.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                .providerConfiguration?[TunnelConstants.profileTextKey] != nil
        }
        if let existing = fromThisBuild.first(where: { [.connected, .connecting, .reasserting, .disconnecting].contains($0.connection.status) })
            ?? fromThisBuild.first(where: { $0.isEnabled })
            ?? fromThisBuild.first
            ?? mine.first(where: { [.connected, .connecting, .reasserting, .disconnecting].contains($0.connection.status) })
            ?? mine.first(where: { $0.isEnabled })
            ?? mine.first {
            return existing
        }

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = TunnelConstants.providerBundleIdentifier
        proto.serverAddress = TunnelConstants.tunnelAddress
        proto.providerConfiguration = providerConfiguration(scope: scope)

        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = proto
        manager.localizedDescription = config.name
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        return manager
    }

    private func providerConfiguration(scope: ProxyScope) -> [String: Any] {
        [
            // v99：方案本身一起下发。原来只下发配置与网关，扩展要靠 App Group 里的 active-profile.json
            // 才知道是哪套方案；写不进去时它就按云盘跑，反诈/百度全串成云盘。
            TunnelConstants.profileTextKey: profileJSONText(activeProfile),
            // v80：配置全文一起带进去。正常签名环境扩展仍读 App Group，读不到才用这份。
            TunnelConstants.configTextKey: ConfigStore.rawJSON(for: activeProfile),
            // v95：网关列表和本次选中的出口一起下发 —— App Group 不可写时，改网关 / 选最快出口仍然生效。
            TunnelConstants.gatewayTextKey: gatewayJSONText(activeProfile.kind),
            TunnelConstants.preferredGatewayHostKey: preferredHostForProvider(activeProfile.kind) ?? "",
            TunnelConstants.proxyScopeKey: scope.rawValue,
            TunnelConstants.proxyAddressModeKey: proxyAddressMode.rawValue,
            TunnelConstants.gatewayEnabledKey: gatewayEnabled,
            TunnelConstants.routingKey: takeOverRoute,
            // v4 的旧键保留，老版本扩展读到它也不会误解成「接管路由」。
            TunnelConstants.fullTunnelKey: scope == .all
        ]
    }

    // MARK: - 计费守护（v76）

    /// 计费流量超过阈值：报警（本地通知 + 界面横幅）、把原因与最近日志落成异常日志文件、自动重启隧道。
    @Published var billingGuardEnabled: Bool = BillingGuardPreference.enabled {
        didSet {
            BillingGuardPreference.enabled = billingGuardEnabled
            billingBaseline = liveDirectBytes
        }
    }
    @Published var billingThresholdMB: Int = BillingGuardPreference.thresholdMB {
        didSet {
            // v77：Step 步进之外（比如以后接输入框）也把值钳在 20–2000，并回写自身，界面与实际一致。
            let clamped = min(2000, max(20, billingThresholdMB))
            if clamped != billingThresholdMB { billingThresholdMB = clamped }  // didSet 内再赋值不会递归
            BillingGuardPreference.thresholdMB = clamped
        }
    }
    @Published private(set) var billingAlert: String?
    /// v81：日志里已知的「网关必 403」域名会自动补进直连名单。
    /// v88：按当前方案（云盘/反诈/百度）各有一份名单；v89 删掉没人显示的 `allowlistCount` 状态。
    private var lastAutoHarvest = Date.distantPast

    /// v81：把 GATEWAY403 的目标域名自动补进**当前方案**的直连名单，60 秒最多一次。
    private func maybeAutoHarvestAllowlist() {
        guard DirectAllowlist.autoHarvestEnabled else { return }
        let now = Date()
        guard now.timeIntervalSince(lastAutoHarvest) >= 60 else { return }
        lastAutoHarvest = now
        // v86（代码评审 MAJOR）：原来这行在主线程读 2000 行日志 + 解析，采样循环每秒都在跑，
        // 日志一长就卡 UI。读文件与域名归并放后台，回主线程只更新计数与写日志。
        let kind = activeProfile.kind
        Task.detached(priority: .utility) {
            let added = DirectAllowlist.autoHarvest(from: ProxyLog.recentLines(limit: 2000), for: kind)
            guard !added.isEmpty else { return }
            await MainActor.run {
                ProxyLog.info("\(kind.title)直连名单自动补充：+\(added.count) → \(added.joined(separator: "、"))")
            }
        }
    }
    /// v78：横幅可以手动清掉，别一直挂在界面上。
    func clearBillingAlert() { billingAlert = nil }
    private var billingBaseline = 0
    private var billingCoolDownUntil: Date?

    /// 每次采样比对一次：跨过阈值才动一次，30 分钟内不重复触发，避免连环重启。
    private func checkBillingGuard(direct: Int) {
        guard billingGuardEnabled else { return }
        if direct < billingBaseline { billingBaseline = direct }        // 计数被清零或隧道重建
        let limit = max(10, billingThresholdMB) * 1024 * 1024
        let delta = direct - billingBaseline
        guard delta >= limit else { return }
        if let until = billingCoolDownUntil, Date() < until {
            billingBaseline = direct
            return
        }
        billingBaseline = direct
        billingCoolDownUntil = Date().addingTimeInterval(30 * 60)
        Task { await raiseBillingAlert(deltaBytes: delta, totalBytes: direct) }
    }

    private func raiseBillingAlert(deltaBytes: Int, totalBytes: Int) async {
        await refreshDiagnostics()
        let headline = "计费流量异常：新增 \(TrafficFormat.bytes(deltaBytes))，累计 \(TrafficFormat.bytes(totalBytes))，阈值 \(billingThresholdMB) MB"
        let offenders = Self.billingOffenders(limit: 5)
        let reason = offenders.isEmpty ? "（最近 4000 行日志里没有解析到计费 SESSION）" : offenders.joined(separator: "\n")
        billingAlert = headline + "\n" + reason
        ProxyLog.error(headline)
        ProxyLog.error("计费去向：\n\(reason)")
        if let saved = saveBillingAlert(headline: headline, reason: reason) {
            ProxyLog.info("计费异常日志已保存：\(saved.lastPathComponent)")
        }
        notify(title: "计费流量超 \(billingThresholdMB) MB", body: headline + "\n" + (offenders.first ?? ""))
        restartTunnel(reason: "计费守护")
    }

    /// 按「计费字节」给最近会话排个序，直接回答「是谁在花计费流量」。
    private static func billingOffenders(limit: Int) -> [String] {
        var stats: [String: (direct: Int, count: Int, exit: String)] = [:]
        for line in ProxyLog.recentLines(limit: 4000) {
            guard let parsed = parseSession(line), !parsed.gateway else { continue }
            var item = stats[parsed.host] ?? (0, 0, parsed.exit)
            item.direct += parsed.bytes
            item.count += 1
            item.exit = parsed.exit
            stats[parsed.host] = item
        }
        return stats.sorted { $0.value.direct > $1.value.direct }
            .prefix(limit)
            .map { "\($0.key)：计费 \(TrafficFormat.bytes($0.value.direct))（\($0.value.count) 条，最近出口 \($0.value.exit)）" }
    }

    /// 异常日志单独存 `billing-alerts/`，不会被隧道启动时的自动清日志删掉。
    private func saveBillingAlert(headline: String, reason: String) -> URL? {
        guard let base = ConfigStore.containerURL() else { return nil }
        let dir = base.appendingPathComponent("billing-alerts", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let name = "计费异常-\(Self.fileStampFormatter.string(from: Date())).txt"
        let url = dir.appendingPathComponent(name)
        let detail = ProxyLog.recentLines(limit: 400).joined(separator: "\n")
        let text = headline + "\n\n计费去向：\n" + reason + "\n\n最近日志：\n" + detail + "\n"
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func notify(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let deliver = {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                let request = UNNotificationRequest(
                    identifier: "billing-alert-\(Int(Date().timeIntervalSince1970))",
                    content: content,
                    trigger: nil)
                center.add(request, withCompletionHandler: nil)
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                deliver()
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { deliver() }
                }
            default:
                break
            }
        }
    }

    /// 自动重启隧道：先把当前连接停掉，等一秒半再起，让扩展用干净状态重建。
    /// v77：抽成通用实现，按传入原因写日志，不再固定写「计费守护」。
    private func restartTunnel(reason: String) {
        guard isActive else { return }
        ProxyLog.info("自动重启隧道（\(reason)）")
        stop()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            await start()
            // v78：旧连接偶尔还没完全停，第一次 start 会抛 configurationInvalid；隔 2 秒再试一次。
            if errorMessage != nil {
                ProxyLog.error("自动重启首次失败，2 秒后重试：\(errorMessage ?? "")")
                errorMessage = nil
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await start()
            }
        }
    }

    // MARK: - 代理范围

    func applyScope(_ newValue: ProxyScope) async {
        ProxyScopePreference.current = newValue
        scope = newValue
        guard let manager, let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            errorMessage = "配置尚未安装，先连接一次即可保存"
            return
        }
        proto.providerConfiguration = providerConfiguration(scope: newValue)
        manager.protocolConfiguration = proto
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            errorMessage = newValue == .all
                ? "已切换为「全部站点走免流网关」，重新连接后生效。"
                : "已切换为「只有规则域名走网关」，重新连接后生效。其余站点经代理直连。"
        } catch {
            errorMessage = describe(error)
        }
    }

    /// 开关「接管默认路由」。关掉后代理不再拦截系统流量：其它 App（腾讯视频离线下载、
    /// 游戏、语音这类 UDP / 私有协议）全部恢复正常，代价是网页也不走本地代理。
    func applyRouteTakeover(_ enabled: Bool) async {
        RoutePreference.current = enabled
        takeOverRoute = enabled
        guard let manager, let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            errorMessage = "配置尚未安装，先连接一次即可保存"
            return
        }
        proto.providerConfiguration = providerConfiguration(scope: scope)
        manager.protocolConfiguration = proto
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            errorMessage = enabled
                ? "已接管默认路由，重新连接后生效（网页走代理，代价是 UDP 类 App 会被丢）"
                : "已关闭接管：其它 App 恢复正常，但网页不再走本地代理，重新连接后生效"
        } catch {
            errorMessage = describe(error)
        }
    }

    /// 把编辑后的网关列表写回 App Group（`cloudpan-direct.json`），隧道下次启动时读取。
    /// 返回 nil 表示保存成功，否则是给人看的错误文案。
    func saveGatewayServers(_ servers: [GatewayEndpoint], for profile: ProxyProfile? = nil) -> String? {
        let target = profile ?? activeProfile
        guard !servers.isEmpty else { return "至少要留一个网关" }
        var policy = effectiveGatewayPolicy(target) ?? target.defaultPolicy
        policy.servers = servers
        return writeGatewayPolicy(policy, for: target)
    }

    /// 把某个网关设成优先：写进 `cloudpan-direct.json` 的 `preferredHost`，隧道下次启动按它排第一。
    /// v96：结果分三态，界面能如实告诉用户「已写盘 / 只本次生效 / 失败」。
    enum GatewayApplyOutcome: Equatable {
        case persisted
        case memoryOnly
        case failed(String)
    }

    func setPreferredGateway(_ endpoint: GatewayEndpoint, for profile: ProxyProfile? = nil) -> GatewayApplyOutcome {
        let target = profile ?? activeProfile
        var policy = effectiveGatewayPolicy(target) ?? target.defaultPolicy
        policy.preferredHost = endpoint.host
        pendingGatewayHosts[target.kind] = endpoint.host
        memoryGateway[target.kind] = policy
        if activeProfile.kind == target.kind { preferredGatewayHost = endpoint.host }
        guard ConfigStore.isContainerWritable() else { return .memoryOnly }
        // 探针通过也可能被后续写失败（空间/权限变更），如实报「只本次生效」而不是假成功。
        return ConfigStore.saveGateway(policy, for: target) ? .persisted : .memoryOnly
    }

    /// 改了反诈白名单后缀后，把已存的反诈配置里的旧后缀一起换掉（配置里跟着体现）。
    func syncFraudSuffix(from old: String, to new: String) -> String? {
        guard !old.isEmpty, !new.isEmpty, old != new else { return nil }
        let current = activeProfile
        let profile = ProxyProfile(kind: .fraud,
                                   fraudVariant: current.fraudVariant,
                                   fraudSuffixA: current.fraudSuffixA,
                                   fraudSuffixB: current.fraudSuffixB)
        let text = ConfigStore.rawJSON(for: profile)
        guard text.contains(old) else { return nil }
        let updated = text.replacingOccurrences(of: old, with: new)
        switch ConfigStore.saveRawJSON(updated, for: profile) {
        case .success:
            if current.kind == .fraud { config = ConfigStore.load() }
            return nil
        case .failure(let error):
            return error.errorDescription ?? "反诈配置写入失败"
        }
    }

    /// 单个网关测延迟：TCP 连上 + CONNECT 握手完成的时间，不经隧道。
    ///
    /// v88：必须带「是哪个方案的网关」——握手身份随方案变（云盘/反诈是 `@后缀`，百度是固定请求头），
    /// 原来一律按当前方案取策略，展开反诈/百度列表测延迟时用的其实是当前方案的握手报文，数字没意义。
    func measureGateway(host: String, port: Int, kind: ProxyProfileKind = .pan) async {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, (1...65535).contains(port) else { return }
        // 用「当前方案的后缀/A-B 变体」构造，别拿默认后缀顶——否则反诈测延迟用的是 A 的默认后缀。
        let saved = activeProfile
        let probeProfile = ProxyProfile(kind: kind, fraudVariant: saved.fraudVariant,
                                        fraudSuffixA: saved.fraudSuffixA, fraudSuffixB: saved.fraudSuffixB)
        let policy = ConfigStore.loadGateway(probeProfile) ?? probeProfile.defaultPolicy
        // v100（评审 MAJOR）：延迟与 403 按「host:port」记。原来只用 host，
        // 同一 IP 两个端口的两条网关会互相覆盖 —— 测的是一条、显示的是另一条。
        let key = "\(trimmed):\(port)"
        gatewayLatency[key] = -1
        let endpoint = GatewayEndpoint(name: trimmed, host: trimmed, port: port)
        let result = await probe(endpoint: endpoint, pathHost: policy.pathHost, port: port,
                                 delHost: policy.delHost, identityHeaders: policy.identityHeaders)
        gatewayLatency[key] = result.reachable ? result.milliseconds : -2
        // v96：只在拿到有效状态码时覆盖；探测失败（拿不到状态）不清掉上次的 403 标记。
        if let status = result.status, status > 0 {
            gatewayStatus[key] = status
        }
    }

    /// 列表里的网关依次测一遍（串行，免得并发抢同一条蜂窝链路把数字测飘）。
    func measureAllGateways(_ endpoints: [GatewayEndpoint], kind: ProxyProfileKind = .pan) async {
        for endpoint in endpoints {
            await measureGateway(host: endpoint.host, port: endpoint.port, kind: kind)
        }
    }

    private func writeGatewayPolicy(_ policy: GatewayPolicy, for profile: ProxyProfile) -> String? {
        // v95：先记进内存，本次运行一定能用上；App Group 可写再落盘。
        memoryGateway[profile.kind] = policy
        guard ConfigStore.isContainerWritable() else { return nil }
        return ConfigStore.saveGateway(policy, for: profile) ? nil : "写入失败：磁盘不可写"
    }

    /// v95：保存网关后给界面的提示 —— App Group 不可写时要说清楚「只是本次生效」。
    var gatewayPersistNote: String {
        appGroupAvailable
            ? "已保存，扩展下次启动直接读 App Group"
            : "已生效（App Group 不可用，本次运行有效）"
    }

    /// v95：当前应生效的网关策略（内存优先，其次 App Group，最后内置预设）。
    func effectiveGatewayPolicy(_ profile: ProxyProfile? = nil) -> GatewayPolicy? {
        let target = profile ?? activeProfile
        return memoryGateway[target.kind] ?? ConfigStore.loadGateway(target)
    }

    /// v95：本次下发给扩展的出口：用户刚选的 > 策略里存的。
    /// v99：按「界面当前方案」取，不再读 ProfileStore —— App Group 不可写时那里永远是云盘。
    private func preferredHostForProvider(_ kind: ProxyProfileKind) -> String? {
        if let pending = pendingGatewayHosts[kind], !pending.isEmpty { return pending }
        return effectiveGatewayPolicy(profile(for: kind))?.preferredHost
    }

    /// 以当前方案为底、只换 kind（反诈的 A/B 后缀等字段要保留）。
    private func profile(for kind: ProxyProfileKind) -> ProxyProfile {
        var copy = activeProfile
        copy.kind = kind
        return copy
    }

    /// v95：把生效的网关策略编码成 JSON 下发；编码失败就回空串，扩展退回 App Group。
    /// v96：同一份策略不重复编码 —— key 由出口列表 / 优先项 / 身份头 / 后缀拼成，变了自己失效。
    private var gatewayJSONCache: (key: String, text: String)?

    /// v99：当前方案编码成 JSON，随 providerConfiguration 下发。
    private func profileJSONText(_ profile: ProxyProfile) -> String {
        guard let data = try? JSONEncoder().encode(profile) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func gatewayJSONText(_ kind: ProxyProfileKind) -> String {
        guard var policy = effectiveGatewayPolicy(profile(for: kind)) else { return "" }
        if let host = preferredHostForProvider(kind), !host.isEmpty { policy.preferredHost = host }
        // v98（评审 MAJOR）：拆成几步再拼，原来 7 项字符串连加会让类型检查超时。
        let serversKey = policy.servers.map { "\($0.host):\($0.port)" }.joined(separator: ",")
        let headersKey = policy.identityHeaders?.joined(separator: ";") ?? ""
        let key = [kind.rawValue, serversKey, policy.preferredHost ?? "", headersKey, policy.pathHost]
            .joined(separator: "|")
        if let cache = gatewayJSONCache, cache.key == key { return cache.text }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(policy),
              let text = String(data: data, encoding: .utf8) else { return "" }
        gatewayJSONCache = (key, text)
        return text
    }

    /// 切换方案后刷新「优先网关」显示（网关列表由界面自己重读）。
    func reloadGatewayPolicy() {
        pendingGatewayHosts.removeValue(forKey: activeProfile.kind)
        preferredGatewayHost = effectiveGatewayPolicy()?.preferredHost
    }

    /// App Group 是否可用：免费 Apple ID 自签时这一项通常是「否」，
    /// 连带 `proxy.log` 写不进也读不到，扩展日志永远是空的。
    var appGroupAvailable: Bool {
        ConfigStore.isContainerWritable()
    }


    private func probe(endpoint: GatewayEndpoint,
                       pathHost: String,
                       port: Int,
                       delHost: Bool,
                       identityHeaders: [String]? = nil) async -> GatewayProbeResult {
        let started = Date()
        let queue = DispatchQueue(label: "com.zaka.baidudirect.probe.\(endpoint.host)")
        let outcome: (reachable: Bool, status: Int?, detail: String) = await withCheckedContinuation { (cont: CheckedContinuation<(reachable: Bool, status: Int?, detail: String), Never>) in
            let once = ProbeOnce()
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: endpoint.port)) else {
                cont.resume(returning: (false, nil, "端口非法"))
                return
            }
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: parameters)

            func finish(_ reachable: Bool, _ status: Int?, _ detail: String) {
                guard once.claim() else { return }
                connection.cancel()
                cont.resume(returning: (reachable, status, detail))
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let request = GatewayHandshake.connectRequest(host: pathHost, port: port, delHost: delHost,
                                                                  identityHeaders: identityHeaders)
                    connection.send(content: request, completion: .contentProcessed { error in
                        if let error {
                            finish(false, nil, "握手发送失败：\(error.localizedDescription)")
                            return
                        }
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                            if let data, let status = GatewayHandshake.statusCode(in: data) {
                                finish(status == 200, status, status == 200 ? "CONNECT 200，隧道可建" : "网关回 \(status)")
                            } else if let error {
                                finish(false, nil, "读响应失败：\(error.localizedDescription)")
                            } else {
                                finish(false, nil, isComplete ? "网关未回状态行就断开" : "响应不是 HTTP")
                            }
                        }
                    })
                case .failed(let error):
                    finish(false, nil, "连接失败：\(error.localizedDescription)")
                case .waiting(let error):
                    finish(false, nil, "等待中：\(error.localizedDescription)")
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) {
                finish(false, nil, "8 秒超时")
            }
        }
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        return GatewayProbeResult(name: endpoint.name,
                                  host: endpoint.host,
                                  reachable: outcome.reachable,
                                  status: outcome.status,
                                  detail: outcome.detail,
                                  milliseconds: elapsed)
    }

    // MARK: - 诊断

    /// 诊断有两条通道：
    /// 1. 优先问扩展（`sendProviderMessage`），拿实时计数；
    /// 2. 扩展不回话时，直接读 App Group 里的 `proxy.log`——扩展写的日志 App 进程也能读，
    ///    这样「扩展到底跑没跑、走到哪一步」不再依赖那条 ad hoc 消息是否通。
    /// v85：给 provider 消息加超时兜底。
    /// 原来 `sendProviderMessage` 不回包时 continuation 永不 resume，`diagnostics` 一直是 nil，
    /// 界面就永远停在「正在读隧道计数」（用户报的「时间长了或杀后台进去不计数」就是这个）。
    private func providerMessage(_ session: NETunnelProviderSession,
                                 _ command: String,
                                 timeout: TimeInterval) async -> Data? {
        let once = ProviderMessageOnce()
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            // v106：把「超时」和「发送失败」分开记，诊断里能看出扩展是没回包还是根本没发出去。
            self?.lastProviderMessageError = "\(Int(timeout)) 秒超时（扩展没有回包）"
            once.finish(nil)
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            once.arm(cont)
            do {
                try session.sendProviderMessage(Data(command.utf8)) { data in once.finish(data) }
            } catch {
                lastProviderMessageError = "发送失败：\(error.localizedDescription)"
                once.finish(nil)
            }
        }
    }

    /// v101：清日志的唯一入口 —— 本地文件 + 扩展内存缓冲一起清，
    /// 否则「清空」之后 `recentLogLines()` 又会从扩展把旧日志拉回来。
    func clearLog() async {
        ProxyLog.clearFile()
        guard isActive, let session = manager?.connection as? NETunnelProviderSession else { return }
        _ = await providerMessage(session, "clearLog", timeout: 2)
    }

    /// v99：日志统一入口。先向扩展要一份（最新、且 App Group 不可写时也能拿到），
    /// 扩展没回话再退回本地文件 / 本进程内存缓冲。
    func recentLogLines(limit: Int = 800) async -> [String] {
        // 隧道没连上时不问扩展：3 秒超时会拖慢调用方（日志卡刷新、查看日志）。
        if isActive, let session = manager?.connection as? NETunnelProviderSession,
           let data = await providerMessage(session, "log", timeout: 3),
           let lines = try? JSONDecoder().decode([String].self, from: data),
           !lines.isEmpty {
            return lines
        }
        return ProxyLog.recentLines(limit: limit)
    }

    func refreshDiagnostics() async {
        await refreshProfileCount()
        // v85：App 被杀后重启时 manager 可能是 nil，先自己重新加载一次，不再干等。
        if manager == nil {
            // v105（截图实锤）：这里原来写的是 `_ = try await loadOrCreateManager()`，
            // 读到的 manager 直接丢了，self.manager 仍是 nil —— 于是 App 冷启动后诊断永远
            // 「取不到 NETunnelProviderSession」，扩展明明在跑也看不到任何计数与日志。
            do { manager = try await loadOrCreateManager() }
            catch { diagnosticsNote = "读取 VPN 配置失败：\(error.localizedDescription)" }
        }
        guard let manager, let session = manager.connection as? NETunnelProviderSession else {
            // v104（诊断日志实锤）：状态显示「已连接」却取不到扩展会话 —— 这正是换签名后
            // 旧 VPN 配置被系统拉起、扩展根本没加载的样子（导出里全是 0、扩展运行=否）。
            // 这种状态下 startVPNTunnel 不会报错，v103 的失败重建触发不到，只能按状态兜底重建一次。
            if canAutoRebuild, status == .connected, manager?.connection.status == .connected {
                lastAutoRebuildAt = Date()
                diagnosticsNote = "隧道显示已连接但取不到扩展会话（多为旧签名留下的配置），正在重建 VPN 配置…"
                diagnosticsNote = await rebuildVPNConfiguration(restart: true)
                return
            }
            if diagnostics == nil {
                diagnostics = TunnelDiagnostics.fallback(config: config,
                                                        log: ProxyLog.recentLines(limit: 40),
                                                        note: "取不到 NETunnelProviderSession（VPN 配置可能未安装）")
            }
            diagnosticsNote = "取不到 NETunnelProviderSession（VPN 配置可能未安装）"
            refreshSystemProxy()
            return
        }

        let response = await providerMessage(session, "diag", timeout: 3)
        if response == nil, isActive, canAutoRebuild {
            // v104（诊断日志实锤）：升级后出现「隧道显示已连接、扩展运行=否、所有计数为 0」——
            // 换签名留下的旧 VPN 配置被系统拉起来了，但扩展进程根本没加载，消息永远不回。
            // 这种状态 startVPNTunnel 不报错，所以 v103 的失败重建触发不到；这里按「已连接但无响应」
            // 兜底重建一次（只做一次，避免反复断网）。
            lastAutoRebuildAt = Date()
            diagnosticsNote = "隧道已连接但扩展没有回应（\(lastProviderMessageError ?? "未知原因")），正在重建 VPN 配置…"
            diagnosticsNote = await rebuildVPNConfiguration(restart: true)
            return
        }
        if let response, !response.isEmpty,
           let decoded = try? JSONDecoder().decode(TunnelDiagnostics.self, from: response) {
            diagnostics = decoded
            diagnosticsNote = nil
        } else {
            // v85：读不到就保留上一次成功的计数，别把界面打成 0；只有从未成功过才给占位。
            if diagnostics == nil {
                diagnostics = TunnelDiagnostics.fallback(config: config,
                                                        log: ProxyLog.recentLines(limit: 40),
                                                        note: "扩展 3 秒没回诊断")
            }
            if let response {
                // v106：扩展确实回了数据但解析不了 —— 与「没回」是两回事，分开报。
                diagnosticsNote = "扩展回了 \(response.count) 字节的诊断，但解析失败"
            } else {
                diagnosticsNote = "扩展没有回诊断：\(lastProviderMessageError ?? "未知原因")"
            }
        }
        refreshSystemProxy()
    }

    /// 把扩展里的流量计量清零（只清计数，不动隧道）。
    /// v64：启动隧道后的自动清理。只清「本次会话」的东西 —— 日志、流量计数 ——
    /// 不动当前 IP（启动流程里紧接着就要查），也不删临时目录（用户可能正在导出文件）。
    func autoClearOnStart() async {
        ProxyLog.clearFile()
        await resetTraffic()
        clearLocalCounters()
    }

    /// 「一键清除缓存」：清日志、清计数、删临时导出文件。
    func clearCache() async {
        await clearLog()
        await resetTraffic()
        clearLocalCounters()
        currentIP = nil
        currentIPNote = nil
        // v98（评审 MAJOR）：删文件不在主线程做，避免 tmp 里文件多时界面卡一下。
        await Task.detached(priority: .utility) { Self.clearTemporaryFiles() }.value
    }

    /// v98（评审 MAJOR）：只删自己导出的文件（诊断 txt、配置 json）。
    /// 原来整个 tmp 目录清空 —— 会把系统/其它组件放在 tmp 的东西一起删掉，误伤面太大。
    nonisolated private static func clearTemporaryFiles() {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory
        guard let items = try? manager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items where isOwnTemporaryFile(item) {
            try? manager.removeItem(at: item)
        }
    }

    nonisolated private static func isOwnTemporaryFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix("CloudPanDirect诊断-")
            || name.hasPrefix("svpn")        // svpn.json / fraud-svpn.json / baidu-svpn.json
            || name.hasPrefix("fraud-svpn")
            || name.hasPrefix("baidu-svpn")
    }

    /// 自动查出口 IP：问一次外部服务，看这条隧道真正的出口 IP。
    func fetchCurrentIP() async {
        currentIPNote = "正在查询…"
        let targets = ["https://api.ipify.org?format=json", "https://myip.ipip.net"]
        for target in targets {
            guard let url = URL(string: target) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if let (data, _) = try? await URLSession.shared.data(for: request),
               let text = String(data: data, encoding: .utf8) {
                let ip = Self.extractIP(from: text)
                if !ip.isEmpty {
                    currentIP = ip
                    currentIPNote = nil
                    return
                }
            }
        }
        currentIP = nil
        currentIPNote = "查不到（可能隧道刚开、或出口把 ipify 拦了）"
    }

    private static func extractIP(from text: String) -> String {
        // ipify 回 {"ip":"1.2.3.4"}；ipip 回「当前 IP：1.2.3.4  来自于：…」
        let patterns = ["\"ip\"\\s*:\\s*\"([0-9a-fA-F:.]+)\"", "([0-9]{1,3}(?:\\.[0-9]{1,3}){3})", "([0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4}){2,7})"]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: text) {
                return String(text[range])
            }
        }
        return ""
    }

    func resetTraffic() async {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        // v98（评审 MAJOR）：加 2 秒超时。原来扩展不回包时 continuation 永不 resume，
        // 启动自动清理与「一键清除缓存」会一直挂着（和 v85 修的 providerMessage 同类问题）。
        _ = await providerMessage(session, "resetTraffic", timeout: 2)
        clearLocalCounters()
        await refreshDiagnostics()
    }

    /// 自检：发一个走系统网络的请求，再看扩展的代理连接数有没有涨。
    /// 涨了 = 系统代理确实作用到了请求上；没涨 = 请求绕过了代理。
    /// 读一遍系统代理设置。这是判断「代理没生效」卡在哪一层最快的信号：
    /// 读不到地址 = 系统没接受 tunnel 的 proxySettings；读到了但连接数不涨 = 请求没被路由到代理。
    func refreshSystemProxy() {
        guard let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            systemProxyText = "读不到系统代理设置"
            return
        }
        let enabled = raw[kCFNetworkProxiesHTTPEnable as String] as? Bool ?? false
        let host = raw[kCFNetworkProxiesHTTPProxy as String] as? String ?? ""
        let port = raw[kCFNetworkProxiesHTTPPort as String] as? Int ?? 0
        systemProxyText = (enabled && !host.isEmpty) ? "\(host):\(port)" : "未设置（系统没有收下代理配置）"
    }

    func runSelfTest() async {
        guard isActive else {
            selfTestText = "隧道未连接，先打开「启用隧道」"
            return
        }
        await refreshDiagnostics()
        let beforeProxy = diagnostics?.proxyConnections ?? 0
        let beforeUs = diagnostics?.usTcp ?? 0
        let beforePackets = diagnostics?.packetCount ?? 0
        let beforeGateway = diagnostics?.trafficGateway ?? 0
        selfTestText = "正在通过隧道请求 https://www.baidu.com …"

        var requestSucceeded = false
        var failureText = ""
        // v82：每次自检用一次性会话 + 随机查询参数。
        // 原来走 URLSession.shared：第二次起点自检会复用 keep-alive / HTTP/2 连接，不再新建 TCP、
        // 不再新增代理 accept，三个计数都不涨，于是被判成「完全绕过了隧道」——纯假阴性。
        let nonce = UUID().uuidString.prefix(8).lowercased()
        if let url = URL(string: "https://www.baidu.com/?_selftest=\(nonce)") {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpMaximumConnectionsPerHost = 1
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 8
            let session = URLSession(configuration: configuration)
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.httpMethod = "HEAD"
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            do {
                _ = try await session.data(for: request)
                requestSucceeded = true
            } catch {
                failureText = error.localizedDescription
            }
            session.invalidateAndCancel()
        }

        // v82：等 1.5 秒再读（原来 600ms，包计数常常还没落账）。
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await refreshDiagnostics()
        let proxy = diagnostics?.proxyConnections ?? 0
        let us = diagnostics?.usTcp ?? 0
        let packets = diagnostics?.packetCount ?? 0
        let gateway = diagnostics?.trafficGateway ?? 0
        let gatewayDelta = TrafficFormat.bytes(max(0, gateway - beforeGateway))

        if proxy > beforeProxy {
            selfTestText = "系统代理已生效：代理连接 \(beforeProxy) → \(proxy)，免流流量 +\(gatewayDelta)"
        } else if us > beforeUs {
            selfTestText = "系统代理没接住，但请求已被用户态栈接管：TCP 连接 \(beforeUs) → \(us)，免流流量 +\(gatewayDelta)。效果一样（同样走网关），这条提示可以忽略。"
        } else if packets > beforePackets {
            selfTestText = "请求只以 IP 包进了隧道（\(beforePackets) → \(packets)），没建 TCP：多半是 UDP/QUIC 流量。这类不过网关，不免流。"
        } else if requestSucceeded {
            refreshSystemProxy()
            let proxyState = systemProxyText ?? "未知"
            selfTestText = "请求成功了，但这次没观察到新连接（代理连接 \(beforeProxy) → \(proxy)，TCP \(beforeUs) → \(us)，IP 包 \(beforePackets) → \(packets)）。系统代理：\(proxyState)。系统代理已设置时这多半是采样时差，不影响免流；显示「未设置」才说明 App 设的代理没被系统收下。"
        } else {
            selfTestText = "请求失败：\(failureText)。代理连接 \(beforeProxy) → \(proxy)，TCP \(beforeUs) → \(us)，IP 包 \(beforePackets) → \(packets)。"
        }
    }

    // MARK: - 导出诊断日志

    /// 把扩展写的日志汇总成一份可直接发人的文本：环境 + 流量总账 + 按域名归账（谁没走网关）
    /// + 最近连接明细 + 日志全文。数据源是 App Group 里的 `proxy.log`，
    /// 扩展每关一条会话就落一行 `SESSION host=… exit=… up=… down=…`。
    func exportLog() async -> URL? {
        await refreshDiagnostics()
        let full = ProxyLog.fullText()
        let lines = full.components(separatedBy: "\n").filter { !$0.isEmpty }

        var stats: [String: HostStat] = [:]
        var sessions: [String] = []
        for line in lines {
            guard let parsed = Self.parseSession(line) else { continue }
            stats[parsed.host, default: HostStat()].merge(exit: parsed.exit, bytes: parsed.bytes, gateway: parsed.gateway)
            sessions.append(line)
        }

        let d = diagnostics
        let totalGateway = d?.trafficGateway ?? 0
        let totalDirect = d?.trafficDirect ?? 0
        let total = totalGateway + totalDirect
        let ratio = total > 0 ? Int((Double(totalGateway) / Double(total)) * 100) : 0
        let device = "\(UIDevice.current.model) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"

        var out: [String] = []
        out.append("CloudPanDirect 免流诊断导出")
        out.append("导出时间：\(Self.stampFormatter.string(from: Date()))")
        out.append("App：\(version)(\(build))    设备：\(device)")
        out.append("隧道：\(statusText)    代理范围：\(scope.displayName)    接管默认路由：\(takeOverRoute ? "是" : "否")")
        out.append("配置：\(config.name)\(config.note.isEmpty ? "" : "（\(config.note)）")")
        out.append("免流出口：\(d?.gatewayText ?? (gatewayEnabled ? "已启用" : "未启用"))")
        out.append("当前网关：\(d?.activeGatewayText ?? "未知")")
        out.append("网关列表：\(d?.gatewayServersText ?? "无")")
        out.append("App Group：\(appGroupAvailable ? "可用" : "不可用")    扩展运行：\(d?.running == true ? "是" : "否")")
        if let d, !d.lastError.isEmpty {
            out.append("最近错误：\(d.lastError)")
        }
        out.append("")
        out.append("== 流量总账 ==")
        out.append("免流（走网关）：\(TrafficFormat.bytes(totalGateway))")
        out.append("计费（没走网关）：\(TrafficFormat.bytes(totalDirect))")
        out.append("合计 \(TrafficFormat.bytes(total)) · 免流占比 \(ratio)%")
        if let d {
            out.append("拆分：代理路径走网关 \(TrafficFormat.bytes(d.trafficProxyGw ?? 0)) / 用户态栈走网关 \(TrafficFormat.bytes(d.trafficStackGw ?? 0))")
            out.append("网关建隧道：\(d.gatewayExits ?? "未测")    并发：\(d.gatewaySlot ?? "未测")")
            out.append("用户态栈 UDP 积压丢弃：\(d.udpPendingDropped ?? 0) 个（v102，非 0 说明 ready 前积压过）")
        out.append("用户态栈：TCP \(d.usTcp ?? 0) 条 / UDP \(d.usUdp ?? 0) 个 / 丢弃 \(d.usDropped ?? 0)    走网关成功 \(d.usGwTcp ?? 0) / 失败 \(d.usGwFail ?? 0) / 直连 \(d.usDirect ?? 0) / 按 IP 走网关 \(d.usIpTunnel ?? 0)"
                + ((d.usQuicDropped ?? 0) > 0 ? " / QUIC 丢弃 \(d.usQuicDropped ?? 0)" : ""))
            out.append("隧道内 IP 包 \(d.packetCount) / 网页 SYN \(d.webSynLeaked ?? 0) / UDP 包 \(d.udpPackets ?? 0)")
            out.append("扩展出网自检：\(d.extProbe ?? "未测")")
        }
        out.append("")

        let sorted = stats.sorted { a, b in
            if a.value.direct == b.value.direct { return a.value.total > b.value.total }
            return a.value.direct > b.value.direct
        }
        out.append("== 按域名汇总（按「计费字节」降序，共 \(sorted.count) 个域名）==")
        if sorted.isEmpty {
            out.append("（还没有 SESSION 记录：要么本次隧道没转流量，要么用的是旧包——旧包的日志没有逐连接明细）")
        } else {
            for (host, stat) in sorted {
                out.append("\(host)    合计 \(TrafficFormat.bytes(stat.total))｜免流 \(TrafficFormat.bytes(stat.gateway))｜计费 \(TrafficFormat.bytes(stat.direct))｜\(stat.count) 条｜最近出口 \(stat.lastExit)")
            }
        }
        out.append("")

        let offenders = sorted.filter { $0.value.direct > 0 }
        out.append("== 没走网关（不免流）的域名：\(offenders.count) 个 ==")
        if offenders.isEmpty {
            out.append("（没有：本次全部流量都走了网关）")
        } else {
            for (host, stat) in offenders.prefix(120) {
                out.append("\(host)    计费 \(TrafficFormat.bytes(stat.direct))（合计 \(TrafficFormat.bytes(stat.total))，\(stat.count) 条，最近 \(stat.lastExit)）")
            }
        }
        out.append("")
        out.append("== 连接明细（最近 300 条 SESSION）==")
        out.append(contentsOf: sessions.suffix(300))
        out.append("")
        out.append("== 扩展日志全文（共 \(lines.count) 行）==")
        out.append(contentsOf: lines)

        let text = out.joined(separator: "\n") + "\n"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudPanDirect诊断-\(Self.fileStampFormatter.string(from: Date())).txt")
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            errorMessage = "导出失败：\(error.localizedDescription)"
            return nil
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let fileStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// 解析扩展写的 `SESSION host=… port=… exit=… up=… down=…`（空格分隔的 key=value）。
    private static func parseSession(_ line: String) -> (host: String, exit: String, bytes: Int, gateway: Bool)? {
        guard line.contains(" SESSION host=") else { return nil }
        var fields: [String: String] = [:]
        for token in line.split(separator: " ") {
            guard let index = token.firstIndex(of: "=") else { continue }
            fields[String(token[token.startIndex..<index])] = String(token[token.index(after: index)...])
        }
        guard let host = fields["host"], let exit = fields["exit"] else { return nil }
        let up = Int(fields["up"] ?? "") ?? 0
        let down = Int(fields["down"] ?? "") ?? 0
        return (host.isEmpty ? "-" : host, exit, max(0, up) + max(0, down), exit.hasPrefix("网关"))
    }

    /// 诊断为空时的分级提示：区分「隧道没连上」与「连上了但扩展没响应」。
    var diagnosticHint: String {
        switch status {
        case .connected:
            return "隧道已连接，但扩展没返回诊断：可能是刚启动还没就绪，等 2 秒再试；若一直为空，说明扩展进程异常退出，请在系统「设置 → 通用 → VPN 与设备管理」里看是否有报错，或删掉旧 VPN 配置后重连。"
        case .connecting, .reasserting, .disconnecting:
            return "隧道正在连接（\(statusText)），等 2 秒再试。"
        default:
            return "隧道未连接（当前状态：\(statusText)）。先在首页点「启用隧道」；如果开关自己弹回，说明扩展没被允许启动——免费证书签的包会这样，packet-tunnel-provider 需要付费开发者账号。"
        }
    }

    /// 把 NEVPNError 的裸错误码翻成人话。
    private func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NEVPNErrorDomain {
            switch ns.code {
            case 1: return "配置无效：扩展缺少 packet-tunnel-provider 能力（免费证书签的包必然如此）"
            case 2: return "配置已存在，先删掉系统 VPN 列表里的旧条目"
            case 3: return "扩展未启用"
            case 4: return "配置未就绪：描述文件与能力不匹配"
            case 5: return "权限不足：需在弹窗里允许添加 VPN 配置"
            default: return "隧道错误 \(ns.code)：\(ns.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}

struct TunnelDiagnostics: Decodable {
    let running: Bool
    let listenHost: String
    let listenPort: Int
    let dns: String
    let name: String
    let note: String
    let packetCount: Int
    let proxyConnections: Int
    let settingsApplied: Bool
    let fullTunnel: Bool
    let lastError: String
    let scope: String?
    let matchHosts: [String]?
    let boundHosts: [String]?
    let recentLog: [String]?
    let gatewayEnabled: Bool?
    let gatewayName: String?
    let gatewayPathHost: String?
    let gatewayServers: [String]?
    let activeGateway: String?
    let proxyAddressMode: String?
    /// 隧道内收到的、发往 80/443 的 TCP SYN 数量（正常应为 0）。
    let webSynLeaked: Int?
    /// 隧道内收到的 UDP 包数：腾讯视频离线下载、QUIC、语音都在这类。
    let udpPackets: Int?
    /// 用户态栈接管的 TCP 连接数 / 转发的 UDP 数据报数 / 丢弃数。
    let usTcp: Int?
    let usUdp: Int?
    let usDropped: Int?
    let usGwTcp: Int?
    let usGwFail: Int?
    let usDirect: Int?
    /// 嗅探不到域名、按目标 IP 走网关的条数（v44）。
    let usIpTunnel: Int?
    /// v67：隧道内被主动丢掉的 QUIC（UDP 443）包数。
    let usQuicDropped: Int?
    /// v102：UDP 流还没 ready 时积压超 64 个被丢掉的包数。语音卡顿时先看这项。
    let udpPendingDropped: Int?
    let trafficGateway: Int?
    let trafficDirect: Int?
    let trafficProxyGw: Int?
    let trafficStackGw: Int?
    /// 扩展自身出网自检结果。
    let extProbe: String?
    /// 扩展侧网关探测：白名单域名 vs 真实目标 的 CONNECT 状态。
    let gatewayProbe: String?
    /// v94：当前实际在用网关的 IP（首页「网关」行的副标题用），拿不到时回退首选网关。
    let activeGatewayHost: String?
    /// 网关并发占用（软上限，超发仍放行）。
    let gatewaySlot: String?
    /// v93：并发的结构化数字，首页三栏直接显示「已用/上限」与超发次数。
    let gatewaySlotUsed: Int?
    let gatewaySlotLimit: Int?
    let gatewaySlotOverflow: Int?
    /// 网关建隧道成功 / 失败的条数。
    let gatewayExits: String?

    var scopeText: String {
        ProxyScope(rawValue: scope ?? "")?.displayName ?? "未知"
    }

    var matchHostsText: String {
        let hosts = matchHosts ?? []
        return hosts.isEmpty ? "未配置" : hosts.joined(separator: "、")
    }

    var boundHostsText: String {
        let hosts = boundHosts ?? []
        return hosts.isEmpty ? "未绑定" : hosts.joined(separator: "、")
    }

    var gatewayText: String {
        guard gatewayEnabled == true else { return "未启用（改头直连 svpn.json）" }
        let name = gatewayName ?? ""
        let host = gatewayPathHost ?? ""
        return host.isEmpty ? name : "\(name) → CONNECT \(host)"
    }

    var gatewayServersText: String {
        let servers = gatewayServers ?? []
        return servers.isEmpty ? "无" : servers.joined(separator: "、")
    }

    var activeGatewayText: String {
        let name = activeGateway ?? ""
        return name.isEmpty ? "尚未建立隧道" : name
    }


    /// v98：`trafficSince` 已随冗余字段一起删掉，这里只留拆分字节（诊断卡「流量细项」那一行要用）。
    var trafficBreakdownText: String {
        "代理路径 \(TrafficFormat.bytes(trafficProxyGw ?? 0)) · 用户态栈 \(TrafficFormat.bytes(trafficStackGw ?? 0))"
    }

    var addressModeText: String {
        ProxyAddressMode(rawValue: proxyAddressMode ?? "")?.displayName ?? "未知"
    }

    /// 扩展没回话时，用本地日志拼一份「最小诊断」，至少能看出扩展走到哪一步。
    static func fallback(config: ProxyConfig, log: [String], note: String) -> TunnelDiagnostics {
        TunnelDiagnostics(
            running: false,
            listenHost: "-",
            listenPort: Int(TunnelConstants.listenPort),
            dns: config.core.dns.server,
            name: config.name,
            note: config.note,
            packetCount: 0,
            proxyConnections: 0,
            settingsApplied: false,
            fullTunnel: false,
            lastError: note,
            scope: nil,
            matchHosts: config.matchHosts,
            boundHosts: nil,
            recentLog: log,
            gatewayEnabled: nil,
            gatewayName: nil,
            gatewayPathHost: nil,
            gatewayServers: nil,
            activeGateway: nil,
            proxyAddressMode: nil,
            webSynLeaked: nil,
            udpPackets: nil,
            usTcp: nil,
            usUdp: nil,
            usDropped: nil,
            usGwTcp: nil,
            usGwFail: nil,
            usDirect: nil,
            usIpTunnel: nil,
            usQuicDropped: nil,
            udpPendingDropped: nil,
            trafficGateway: nil,
            trafficDirect: nil,
            trafficProxyGw: nil,
            trafficStackGw: nil,
            extProbe: nil,
            gatewayProbe: nil,
            activeGatewayHost: nil,
            gatewaySlot: nil,
            gatewaySlotUsed: nil,
            gatewaySlotLimit: nil,
            gatewaySlotOverflow: nil,
            gatewayExits: nil
        )
    }
}

struct GatewayProbeResult: Identifiable {
    let id = UUID()
    let name: String
    let host: String
    let reachable: Bool
    let status: Int?
    let detail: String
    let milliseconds: Int
}

final class ProbeOnce {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

enum ProxyAddressModePreference {
    private static let key = TunnelConstants.proxyAddressModeKey

    static var current: ProxyAddressMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: key),
               let value = ProxyAddressMode(rawValue: raw) {
                return value
            }
            return .tunnel
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

enum GatewayPreference {
    private static let key = TunnelConstants.gatewayEnabledKey

    static var enabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: key) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: key)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }
}

enum RoutePreference {
    private static let key = TunnelConstants.routingKey

    static var current: Bool {
        get {
            if UserDefaults.standard.object(forKey: key) != nil {
                return UserDefaults.standard.bool(forKey: key)
            }
            return true
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

enum ProxyScopePreference {
    private static let key = TunnelConstants.proxyScopeKey
    private static let legacyKey = "fullTunnelEnabled"

    static var current: ProxyScope {
        get {
            if let raw = UserDefaults.standard.string(forKey: key), let value = ProxyScope(rawValue: raw) {
                return value
            }
            if UserDefaults.standard.object(forKey: legacyKey) != nil {
                return UserDefaults.standard.bool(forKey: legacyKey) ? .all : .matched
            }
            return .all
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// 扩展回给 `traffic` 指令的精简负载。
private struct TrafficPayload: Decodable {
    let gateway: Int
    let direct: Int
}

/// 导出时按域名归账：合计 / 走网关 / 没走网关 / 连接数 / 最近出口。
struct HostStat {
    var total = 0
    var gateway = 0
    var direct = 0
    var count = 0
    var lastExit = ""

    mutating func merge(exit: String, bytes: Int, gateway: Bool) {
        total += bytes
        if gateway { self.gateway += bytes } else { direct += bytes }
        count += 1
        lastExit = exit
    }
}

/// v76：计费守护的偏好。默认开启、阈值 100MB。
enum BillingGuardPreference {
    private static let enabledKey = "billing.guard"
    private static let thresholdKey = "billing.thresholdMB"

    static var enabled: Bool {
        get { (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var thresholdMB: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: thresholdKey)
            return value > 0 ? value : 100
        }
        set { UserDefaults.standard.set(newValue, forKey: thresholdKey) }
    }
}

/// v85：provider 消息的回调只允许结算一次（超时与正常回包竞速），否则 continuation 会被 resume 两次。
private final class ProviderMessageOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Data?, Never>?

    func arm(_ continuation: CheckedContinuation<Data?, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ value: Data?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
