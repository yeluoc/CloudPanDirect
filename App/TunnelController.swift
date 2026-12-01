import AVFoundation
import AVKit
import CFNetwork
import Foundation
import Network
import NetworkExtension
import UIKit

/// App 侧对隧道的控制：安装/更新 VPN 配置、启动与停止、观察连接状态。
@MainActor
final class TunnelController: ObservableObject {

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var config: ProxyConfig
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published private(set) var diagnostics: TunnelDiagnostics?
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
    /// 「合计 X · 免流占比 Y%」，按实时字节算（不再依赖「刷新诊断」）。
    var trafficSummaryText: String {
        let total = liveGatewayBytes + liveDirectBytes
        guard total > 0 else { return "合计 0 B · 免流占比 0%" }
        let ratio = Int((Double(liveGatewayBytes) / Double(total) * 100).rounded())
        return "合计 \(TrafficFormat.bytes(total)) · 免流占比 \(ratio)%"
    }

    /// 出口 IP（打开页面自动查一次，清缓存后再查）。
    @Published private(set) var currentIP: String?
    @Published private(set) var currentIPNote: String?
    /// 每个网关的延迟（键是 host）：nil=没测过，-1=正在测，-2=不通，>=0 毫秒。
    @Published private(set) var gatewayLatency: [String: Int] = [:]
    /// 手动指定的优先网关 host：点「用这个」后写进 App Group，重连隧道生效。
    @Published private(set) var preferredGatewayHost: String? = (ConfigStore.loadGateway() ?? .cloudPanDirect).preferredHost
    /// 实时流量曲线：最近 60 个采样点，每点 1 秒。
    @Published private(set) var trafficSeries: [TrafficSample] = []
    @Published private(set) var gatewayRateNow: Double = 0
    @Published private(set) var directRateNow: Double = 0
    static let trafficCapacity = 60

    private var trafficTimer: Timer?
    private var trafficBaseline: (at: Date, gateway: Int, direct: Int)?
    private var trafficPolling = false

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    init() {
        config = ConfigStore.load()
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
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            self.manager = manager
            try manager.connection.startVPNTunnel()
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
    func saveConfigText(_ text: String, for profile: ProxyProfile = ProfileStore.load()) -> Result<ProxyConfig, ConfigError> {
        let result = ConfigStore.saveRawJSON(text, for: profile)
        if case .success(let updated) = result, ProfileStore.load().kind == profile.kind {
            config = updated
        }
        return result
    }

    func reloadConfig() {
        config = ConfigStore.load()
    }

    func refreshStatus() {
        status = manager?.connection.status ?? .invalid
        if isActive {
            if trafficTimer == nil { startTrafficPolling() }
        } else {
            stopTrafficPolling()
            resetTrafficSeries()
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

    /// v71：速率显示与曲线都走 4 点指数平滑。原来直接拿「两次采样的差 / 时间差」，
    /// 采样间隔一抖曲线就出现尖峰（用户说的「跳点」），平滑后读数稳定、峰值也不再虚高。
    private var gatewayRateEMA = 0.0
    private var directRateEMA = 0.0

    private func resetTrafficSeries() {
        trafficSeries.removeAll()
        trafficBaseline = nil
        gatewayRateEMA = 0
        directRateEMA = 0
        gatewayRateNow = 0
        directRateNow = 0
    }

    /// 每秒向扩展要一次累计字节，用相邻两次的差值算速率。
    func pollTraffic() async {
        guard isActive, !trafficPolling,
              let session = manager?.connection as? NETunnelProviderSession else { return }
        trafficPolling = true
        defer { trafficPolling = false }
        let data: Data? = await withCheckedContinuation { cont in
            do {
                try session.sendProviderMessage(Data("traffic".utf8)) { cont.resume(returning: $0) }
            } catch {
                cont.resume(returning: nil)
            }
        }
        guard let data,
              let payload = try? JSONDecoder().decode(TrafficPayload.self, from: data) else { return }
        let now = Date()
        var gatewayRate = 0.0
        var directRate = 0.0
        if let base = trafficBaseline {
            let dt = max(0.25, now.timeIntervalSince(base.at))
            gatewayRate = max(0, Double(payload.gateway - base.gateway) / dt)
            directRate = max(0, Double(payload.direct - base.direct) / dt)
        }
        liveGatewayBytes = payload.gateway
        liveDirectBytes = payload.direct
        trafficBaseline = (now, payload.gateway, payload.direct)
        let alpha = 0.35
        gatewayRateEMA = gatewayRateEMA * (1 - alpha) + gatewayRate * alpha
        directRateEMA = directRateEMA * (1 - alpha) + directRate * alpha
        gatewayRateNow = gatewayRateEMA
        directRateNow = directRateEMA
        // v69：每秒把同一份数字推进画中画浮窗（没开浮窗时这里直接返回，零开销）。
        NetSpeedPiP.shared.update(gatewayRate: TrafficFormat.rate(gatewayRateEMA),
                                  directRate: TrafficFormat.rate(directRateEMA),
                                  gatewayTotal: TrafficFormat.bytes(payload.gateway),
                                  directTotal: TrafficFormat.bytes(payload.direct))
        trafficSeries.append(TrafficSample(at: now, gatewayRate: gatewayRateEMA, directRate: directRateEMA))
        if trafficSeries.count > Self.trafficCapacity {
            trafficSeries.removeFirst(trafficSeries.count - Self.trafficCapacity)
        }
    }

    /// v69：开 App 外的网速浮窗。锚点视图还没进层级时先记下意图，回到界面再点一次即可。
    func startPiP() {
        guard NetSpeedPiP.shared.isSupported else {
            errorMessage = "这台设备不支持画中画悬浮窗"
            return
        }
        if !NetSpeedPiP.shared.start() {
            errorMessage = "悬浮窗还没准备好（锚点没进视图层级），稍等一秒再点一次"
        }
    }

    func stopPiP() { NetSpeedPiP.shared.stop() }

    private func loadOrCreateManager() async throws -> NETunnelProviderManager {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let existing = managers.first(where: { manager in
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { return false }
            return proto.providerBundleIdentifier == TunnelConstants.providerBundleIdentifier
        }) {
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
            TunnelConstants.providerConfigKey: TunnelConstants.configFileName,
            TunnelConstants.proxyScopeKey: scope.rawValue,
            TunnelConstants.proxyAddressModeKey: proxyAddressMode.rawValue,
            TunnelConstants.gatewayEnabledKey: gatewayEnabled,
            TunnelConstants.routingKey: takeOverRoute,
            // v4 的旧键保留，老版本扩展读到它也不会误解成「接管路由」。
            TunnelConstants.fullTunnelKey: scope == .all
        ]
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
    func saveGatewayServers(_ servers: [GatewayEndpoint], for profile: ProxyProfile = ProfileStore.load()) -> String? {
        guard !servers.isEmpty else { return "至少要留一个网关" }
        var policy = ConfigStore.loadGateway(profile) ?? profile.defaultPolicy
        policy.servers = servers
        return writeGatewayPolicy(policy, for: profile)
    }

    /// 把某个网关设成优先：写进 `cloudpan-direct.json` 的 `preferredHost`，隧道下次启动按它排第一。
    func setPreferredGateway(_ endpoint: GatewayEndpoint, for profile: ProxyProfile = ProfileStore.load()) -> String? {
        var policy = ConfigStore.loadGateway(profile) ?? profile.defaultPolicy
        policy.preferredHost = endpoint.host
        guard let error = writeGatewayPolicy(policy, for: profile) else {
            if ProfileStore.load().kind == profile.kind { preferredGatewayHost = endpoint.host }
            return nil
        }
        return error
    }

    /// 改了反诈白名单后缀后，把已存的反诈配置里的旧后缀一起换掉（配置里跟着体现）。
    func syncFraudSuffix(from old: String, to new: String) -> String? {
        guard !old.isEmpty, !new.isEmpty, old != new else { return nil }
        let current = ProfileStore.load()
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
    func measureGateway(host: String, port: Int) async {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, (1...65535).contains(port) else { return }
        let policy = ConfigStore.loadGateway() ?? .cloudPanDirect
        gatewayLatency[trimmed] = -1
        let endpoint = GatewayEndpoint(name: trimmed, host: trimmed, port: port)
        let result = await probe(endpoint: endpoint, pathHost: policy.pathHost, port: port, delHost: policy.delHost)
        gatewayLatency[trimmed] = result.reachable ? result.milliseconds : -2
    }

    /// 列表里的网关依次测一遍（串行，免得并发抢同一条蜂窝链路把数字测飘）。
    func measureAllGateways(_ endpoints: [GatewayEndpoint]) async {
        for endpoint in endpoints {
            await measureGateway(host: endpoint.host, port: endpoint.port)
        }
    }

    private func writeGatewayPolicy(_ policy: GatewayPolicy, for profile: ProxyProfile) -> String? {
        guard ConfigStore.containerURL() != nil else { return "App Group 不可用，网关配置写不进去" }
        return ConfigStore.saveGateway(policy, for: profile) ? nil : "写入失败：磁盘不可写"
    }

    /// 切换方案后刷新「优先网关」显示（网关列表由界面自己重读）。
    func reloadGatewayPolicy() {
        preferredGatewayHost = ConfigStore.loadGateway()?.preferredHost
    }

    /// App Group 是否可用：免费 Apple ID 自签时这一项通常是「否」，
    /// 连带 `proxy.log` 写不进也读不到，扩展日志永远是空的。
    var appGroupAvailable: Bool {
        ConfigStore.containerURL() != nil
    }

    var logLineCount: Int {
        ProxyLog.recentLines(limit: 3000).count
    }

    private func probe(endpoint: GatewayEndpoint,
                       pathHost: String,
                       port: Int,
                       delHost: Bool) async -> GatewayProbeResult {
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
                    let request = GatewayHandshake.connectRequest(host: pathHost, port: port, delHost: delHost)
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
    func refreshDiagnostics() async {
        guard let manager, let session = manager.connection as? NETunnelProviderSession else {
            diagnostics = TunnelDiagnostics.fallback(
                config: config,
                log: ProxyLog.recentLines(limit: 40),
                note: "取不到 NETunnelProviderSession（VPN 配置可能未安装）"
            )
            return
        }
        do {
            let response = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                do {
                    try session.sendProviderMessage(Data("diag".utf8)) { data in
                        cont.resume(returning: data)
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
            if let response, !response.isEmpty,
               let decoded = try? JSONDecoder().decode(TunnelDiagnostics.self, from: response) {
                diagnostics = decoded
            } else {
                diagnostics = TunnelDiagnostics.fallback(
                    config: config,
                    log: ProxyLog.recentLines(limit: 40),
                    note: "扩展没返回数据"
                )
            }
        } catch {
            diagnostics = TunnelDiagnostics.fallback(
                config: config,
                log: ProxyLog.recentLines(limit: 40),
                note: describe(error)
            )
        }
        refreshSystemProxy()
    }

    /// 把扩展里的流量计量清零（只清计数，不动隧道）。
    /// 「一键清除缓存」：清日志、清计数、清曲线、删临时导出文件。
    /// v64：启动隧道后的自动清理。只清「本次会话」的东西——日志、流量计数、速率曲线——
    /// 不动当前 IP（启动流程里紧接着就要查），也不删临时目录（用户可能正在导出文件）。
    func autoClearOnStart() async {
        ProxyLog.clearFile()
        await resetTraffic()
        resetTrafficSeries()
        liveGatewayBytes = 0
        liveDirectBytes = 0
    }

    func clearCache() async {
        ProxyLog.clearFile()
        await resetTraffic()
        resetTrafficSeries()
        liveGatewayBytes = 0
        liveDirectBytes = 0
        currentIP = nil
        currentIPNote = nil
        Self.clearTemporaryFiles()
    }

    private static func clearTemporaryFiles() {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory
        guard let items = try? manager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            try? manager.removeItem(at: item)
        }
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
        _ = try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            do {
                try session.sendProviderMessage(Data("resetTraffic".utf8)) { data in
                    cont.resume(returning: data)
                }
            } catch {
                cont.resume(throwing: error)
            }
        }
        resetTrafficSeries()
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
        if let url = URL(string: "https://www.baidu.com/") {
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.httpMethod = "HEAD"
            do {
                _ = try await URLSession.shared.data(for: request)
                requestSucceeded = true
            } catch {
                failureText = error.localizedDescription
            }
        }

        // 用户态栈接管是异步的：等半秒再读，免得把手快当成没生效。
        try? await Task.sleep(nanoseconds: 600_000_000)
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
            selfTestText = "请求成功了，但隧道没看到它：这条请求完全绕过了隧道（既没走系统代理，也没走用户态栈）。代理连接 \(beforeProxy) → \(proxy)，TCP \(beforeUs) → \(us)，IP 包 \(beforePackets) → \(packets)。"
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
            out.append("用户态栈：TCP \(d.usTcp ?? 0) 条 / UDP \(d.usUdp ?? 0) 个 / 丢弃 \(d.usDropped ?? 0)    走网关成功 \(d.usGwTcp ?? 0) / 失败 \(d.usGwFail ?? 0) / 直连 \(d.usDirect ?? 0) / 按 IP 走网关 \(d.usIpTunnel ?? 0) / 缺域名 \(d.usHostMiss ?? 0)"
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
    /// 是否因为「系统没采纳代理」自动回退过路由。
    let autoReverted: Bool?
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
    let usHostMiss: Int?
    /// 嗅探不到域名、按目标 IP 走网关的条数（v44）。
    let usIpTunnel: Int?
    /// v67：隧道内被主动丢掉的 QUIC（UDP 443）包数。
    let usQuicDropped: Int?
    let trafficGateway: Int?
    let trafficDirect: Int?
    let trafficProxyGw: Int?
    let trafficStackGw: Int?
    let trafficSince: String?
    /// 扩展自身出网自检结果。
    let extProbe: String?
    /// 扩展侧网关探测：白名单域名 vs 真实目标 的 CONNECT 状态。
    let gatewayProbe: String?
    /// 「云盘直连.apk」里 svpn.json 指的那条出口（220.181.7.1:443）探测结果。
    let apkExitProbe: String?
    /// 网关并发占用（软上限，超发仍放行）。
    let gatewaySlot: String?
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

    var trafficDirectText: String { TrafficFormat.bytes(trafficDirect ?? 0) }
    var trafficBreakdownText: String {
        let since = trafficSince.map { "（自 \($0) 起）" } ?? ""
        return "代理路径 \(TrafficFormat.bytes(trafficProxyGw ?? 0)) · 用户态栈 \(TrafficFormat.bytes(trafficStackGw ?? 0))\(since)"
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
            autoReverted: nil,
            webSynLeaked: nil,
            udpPackets: nil,
            usTcp: nil,
            usUdp: nil,
            usDropped: nil,
            usGwTcp: nil,
            usGwFail: nil,
            usDirect: nil,
            usHostMiss: nil,
            usIpTunnel: nil,
            usQuicDropped: nil,
            trafficGateway: nil,
            trafficDirect: nil,
            trafficProxyGw: nil,
            trafficStackGw: nil,
            trafficSince: nil,
            extProbe: nil,
            gatewayProbe: nil,
            apkExitProbe: nil,
            gatewaySlot: nil,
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

/// 一次流量采样：1 秒一个点，用来画曲线。
struct TrafficSample: Identifiable {
    let id = UUID()
    let at: Date
    let gatewayRate: Double
    let directRate: Double
}

/// 扩展回给 `traffic` 指令的精简负载。
private struct TrafficPayload: Decodable {
    let gateway: Int
    let direct: Int
    let proxyGateway: Int
    let stackGateway: Int
    let uptime: Int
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


// MARK: - 网速悬浮窗（画中画，v70）

/// App 外的网速浮窗。v69 走「视频通话画中画」，在没有真实通话的 App 里系统直接不理
/// `startPictureInPicture()`（用户反馈「没反应」，日志里连一行都没有）；v70 换成
/// 「sample buffer 画中画」这条常规通道：我们自己往 `AVSampleBufferDisplayLayer` 喂帧，
/// 每秒一帧就够，系统把它当成一个正在播放的流，浮窗就能升空。
/// 每个阶段都写日志（支持/锚点/首帧/possible/启动/失败），下次一看诊断就知道卡在哪。
@MainActor
final class NetSpeedPiP: NSObject {

    static let shared = NetSpeedPiP()

    private let layer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var timer: Timer?
    private weak var anchor: UIView?
    private var lines: (gateway: String, direct: String) = ("免流 —", "计费 —")
    private(set) var isActive = false
    private var wantRunning = false
    private var lastPossible = false
    private var loggedFirstFrame = false
    /// v73：显示层的时间基。`AVSampleBufferDisplayLayer` 没有 timebase 时会一直停在 idle，
    /// enqueue 的帧不渲染（用户看到的黑底 + 系统"视频占位"图标就是 idle）。
    private var timebase: CMTimebase?

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    /// 锚点：一个常驻在层级里的视图，显示层挂在它身上。
    /// v72：显示层尺寸必须**等于锚点尺寸且不被裁剪** —— v71 把 320×180 的层塞进 2×2 + clipsToBounds
    /// 的视图里，系统只取到 2×2 的可见区域，画中画里自然只有一块黑底（用户看到的「黑色播放器」）。
    func attach(_ view: UIView) {
        anchor = view
        if layer.superlayer == nil {
            layer.videoGravity = .resizeAspect
            view.layer.addSublayer(layer)
            prepareTimebase()
        }
        layer.frame = view.bounds
    }

    /// 给显示层挂一个跟着系统时钟走的时间基，并把 rate 设为 1（正常播放速度）。
    private func prepareTimebase() {
        guard timebase == nil else { return }
        let clock = CMClockGetHostTimeClock()
        var made: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                              sourceClock: clock,
                                              timebaseOut: &made) == noErr,
              let tb = made else {
            ProxyLog.error("画中画：时间基创建失败，帧不会渲染")
            return
        }
        CMTimebaseSetTime(tb, time: CMClockGetTime(clock))
        CMTimebaseSetRate(tb, rate: 1)
        timebase = tb
        layer.controlTimebase = tb
        ProxyLog.info("画中画：时间基已就绪")
    }

    /// 锚点布局变化时同步显示层尺寸（UIView 子类在 layoutSubviews 里调）。
    func syncLayer(to bounds: CGRect) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        layer.frame = bounds
    }

    @discardableResult
    func start() -> Bool {
        guard isSupported else {
            ProxyLog.error("画中画：本机不支持（isPictureInPictureSupported=false）")
            return false
        }
        guard let anchor, anchor.window != nil else {
            ProxyLog.error("画中画：锚点视图还没进窗口层级")
            return false
        }
        wantRunning = true
        activateAudio()
        if controller == nil { buildController() }
        renderFrame()
        poll()
        timer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        self.timer = timer
        ProxyLog.info("画中画：已请求（possible=\(controller?.isPictureInPicturePossible ?? false)）")
        return true
    }

    func stop() {
        wantRunning = false
        controller?.stopPictureInPicture()
        controller = nil
        timer?.invalidate()
        timer = nil
        isActive = false
        lastPossible = false
        layer.flush()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        ProxyLog.info("画中画：已关闭")
    }

    /// 每秒由采样循环推进：免流速率 / 计费速率 / 免流总量 / 计费总量。
    func update(gatewayRate: String, directRate: String, gatewayTotal: String, directTotal: String) {
        lines = ("免流 \(gatewayTotal)  \(gatewayRate)", "计费 \(directTotal)  \(directRate)")
    }

    // MARK: 内部

    private func activateAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            ProxyLog.error("画中画：音频会话没起来 \(error.localizedDescription)")
        }
    }

    private func buildController() {
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer,
                                                                playbackDelegate: self)
        let made = AVPictureInPictureController(contentSource: source)
        made.delegate = self
        made.canStartPictureInPictureAutomaticallyFromInline = true
        controller = made
    }

    private func poll() {
        guard wantRunning else { return }
        renderFrame()
        guard let controller else { return }
        let possible = controller.isPictureInPicturePossible
        if possible != lastPossible {
            lastPossible = possible
            ProxyLog.info("画中画：isPictureInPicturePossible=\(possible)")
        }
        if possible, !controller.isPictureInPictureActive, !isActive {
            controller.startPictureInPicture()
        }
    }

    private func renderFrame() {
        let width = 320
        let height = 180
        // v71：黑块的原因是把 UIKit 文字画在「已翻转」的位图上下文里，文字落到了可视区外，
        // 只剩我们自己填的黑底。现在先用 UIGraphicsImageRenderer 在标准 UIKit 坐标里把整帧画成 UIImage，
        // 再翻一次坐标系把 CGImage 贴进 CVPixelBuffer —— 只翻一次，位置就对了。
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { rendererContext in
            UIColor.black.setFill()
            rendererContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let gatewayAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 24, weight: .semibold),
                .foregroundColor: UIColor(red: 0.35, green: 0.92, blue: 0.55, alpha: 1),
                .paragraphStyle: paragraph
            ]
            let directAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 20, weight: .medium),
                .foregroundColor: UIColor(red: 1.0, green: 0.66, blue: 0.30, alpha: 1),
                .paragraphStyle: paragraph
            ]
            (lines.gateway as NSString).draw(in: CGRect(x: 0, y: 42, width: CGFloat(width), height: 32),
                                             withAttributes: gatewayAttributes)
            (lines.direct as NSString).draw(in: CGRect(x: 0, y: 96, width: CGFloat(width), height: 30),
                                            withAttributes: directAttributes)
        }
        guard let cgImage = image.cgImage else {
            ProxyLog.error("画中画：UIImage 取不到 cgImage，本帧跳过")
            return
        }
        var buffer: CVPixelBuffer?
        // v73：必须带 IOSurface 属性。普通 CVPixelBuffer 没有 IOSurface 后备存储时，
        // AVSampleBufferDisplayLayer 会静默拒收，层一直 idle、画面全黑。
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let pixelBuffer = buffer else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: base,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                      space: space,
                                      bitmapInfo: info) else { return }
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        enqueue(pixelBuffer)
    }

    private func enqueue(_ pixelBuffer: CVPixelBuffer) {
        // v73：failed 或「解码器要求 flush」时先把层复位，否则后面所有帧都会被丢掉。
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
        }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                          imageBuffer: pixelBuffer,
                                                          formatDescriptionOut: &format) == noErr,
              let formatDescription = format else { return }
        // v73：PTS 必须来自时间基（或单调递增），否则层认为「没有可播的时间轴」，画面不动。
        let now = timebase.map { CMTimebaseGetTime($0) } ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1),
                                        presentationTimeStamp: now,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                      imageBuffer: pixelBuffer,
                                                      formatDescription: formatDescription,
                                                      sampleTiming: &timing,
                                                      sampleBufferOut: &sample) == noErr,
              let sampleBuffer = sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let raw = CFArrayGetValueAtIndex(attachments, 0)
            let dictionary = unsafeBitCast(raw, to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        layer.enqueue(sampleBuffer)
        if !loggedFirstFrame {
            loggedFirstFrame = true
            ProxyLog.info("画中画：首帧已入队 \(Int(layer.frame.width))×\(Int(layer.frame.height))，status=\(layer.status.rawValue)"
                + "，ready=\(layer.isReadyForMoreMediaData)，timebase=\(timebase != nil)")
        }
    }
}

extension NetSpeedPiP: AVPictureInPictureControllerDelegate {

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        ProxyLog.info("画中画：已启动")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = false
        ProxyLog.info("画中画：已停止")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        isActive = false
        ProxyLog.error("画中画：启动失败 \(error.localizedDescription)")
    }
}

extension NetSpeedPiP: AVPictureInPictureSampleBufferPlaybackDelegate {

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
