import CFNetwork
import Foundation
import Network
import NetworkExtension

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
    @Published private(set) var selfTestText: String?
    /// 系统代理设置（App 侧读 CFNetwork）：显示成 `198.18.0.1:7078` 说明系统收下了，显示「未设置」就是没生效。
    @Published private(set) var systemProxyText: String?
    @Published private(set) var gatewayProbeText: String?
    @Published private(set) var gatewayProbeResults: [GatewayProbeResult] = []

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
            let manager = try await withTimeout(12, label: "读取 VPN 配置") { try await self.loadOrCreateManager() }
            self.manager = manager
            refreshStatus()
        } catch {
            errorMessage = describe(error)
        }
    }

    func start() async {
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await withTimeout(20, label: "建立 VPN 会话") {
                let manager = try await self.loadOrCreateManager()
                manager.isEnabled = true
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
                self.manager = manager
                try manager.connection.startVPNTunnel()
                return manager
            }
            refreshStatus()
        } catch {
            errorMessage = describe(error)
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        refreshStatus()
    }

    struct TunnelTimeoutError: LocalizedError {
        let label: String
        let seconds: Double
        var errorDescription: String? { "\(label) 超过 \(Int(seconds)) 秒没有回应" }
    }

    /// 系统在「保存/读取 VPN 配置」这一步可能长时间不回调——尤其当扩展签名与描述文件对不上时。
    /// 不设超时的话界面会永远转圈、按钮全灰，用户连「重装」都点不了。
    private func withTimeout<T>(_ seconds: Double, label: String,
                                operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TunnelTimeoutError(label: label, seconds: seconds)
            }
            guard let result = try await group.next() else {
                throw TunnelTimeoutError(label: label, seconds: seconds)
            }
            group.cancelAll()
            return result
        }
    }

    /// 保存配置文本；成功后同步刷新界面上的规则摘要。
    @discardableResult
    func saveConfigText(_ text: String) -> Result<ProxyConfig, ConfigError> {
        let result = ConfigStore.saveRawJSON(text)
        if case .success(let updated) = result {
            config = updated
        }
        return result
    }

    func reloadConfig() {
        config = ConfigStore.load()
    }

    func refreshStatus() {
        status = manager?.connection.status ?? .invalid
    }

    /// 换扩展类型（packet-tunnel → app-proxy）后，系统里那条旧配置必须删掉重建，
    /// 否则会拿旧的隧道配置去起一个新的 App 代理，表现就是「配置无效 / 连不上」。
    static let schemeVersion = 23
    private static let schemeVersionKey = "proxySchemeVersion"

    private func purgeStaleManagersIfNeeded() async throws {
        guard UserDefaults.standard.integer(forKey: Self.schemeVersionKey) < Self.schemeVersion else { return }
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        var removed = 0
        for manager in all {
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
                  proto.providerBundleIdentifier == TunnelConstants.providerBundleIdentifier else { continue }
            try? await manager.removeFromPreferences()
            removed += 1
        }
        self.manager = nil
        UserDefaults.standard.set(Self.schemeVersion, forKey: Self.schemeVersionKey)
        if removed > 0 {
            errorMessage = "已删除 \(removed) 条旧隧道配置（换成逐流接管后必须重建），请重新连接"
        }
    }

    /// 手动重装：删掉本 App 的所有 VPN 配置后重新建一条。签名换过、能力换过都该点一次。
    func resetConfiguration() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let removed = try await withTimeout(20, label: "重装 VPN 配置") { try await self.performReset() }
            errorMessage = "已删除 \(removed) 条旧配置并重新安装，重新连接试试"
        } catch {
            errorMessage = describe(error)
        }
    }

    private func performReset() async throws -> Int {
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        var removed = 0
        for manager in all {
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
                  proto.providerBundleIdentifier == TunnelConstants.providerBundleIdentifier else { continue }
            try? await manager.removeFromPreferences()
            removed += 1
        }
        self.manager = nil
        refreshStatus()
        let created = try await loadOrCreateManager()
        self.manager = created
        refreshStatus()
        return removed
    }

    private func loadOrCreateManager() async throws -> NETunnelProviderManager {
        try await purgeStaleManagersIfNeeded()
        let managers = try await withTimeout(10, label: "读取已有 VPN 配置") {
            try await NEAppProxyProviderManager.loadAllFromPreferences()
        }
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

        let manager = NEAppProxyProviderManager()
        manager.protocolConfiguration = proto
        manager.localizedDescription = config.name
        manager.isEnabled = true
        try await withTimeout(12, label: "保存 VPN 配置") {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        return manager
    }

    private func providerConfiguration(scope: ProxyScope) -> [String: Any] {
        [
            TunnelConstants.providerConfigKey: TunnelConstants.configFileName,
            TunnelConstants.proxyScopeKey: scope.rawValue,
            TunnelConstants.proxyAddressModeKey: proxyAddressMode.rawValue,
            TunnelConstants.gatewayEnabledKey: gatewayEnabled,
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

    /// 开关免流网关（云盘直连）。关掉就走 `svpn.json` 的改头直连写法。
    func applyGateway(_ enabled: Bool) async {
        GatewayPreference.enabled = enabled
        gatewayEnabled = enabled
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
                ? "已启用云盘直连网关，重新连接后生效"
                : "已关闭网关，改用 svpn.json 的改头直连，重新连接后生效"
        } catch {
            errorMessage = describe(error)
        }
    }

    /// 切换系统代理地址走法：127.0.0.1 或隧道地址 198.18.0.1（后者会把它自己的 /32 纳入隧道路由）。
    func applyProxyAddressMode(_ mode: ProxyAddressMode) async {
        ProxyAddressModePreference.current = mode
        proxyAddressMode = mode
        guard let manager, let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            errorMessage = "配置尚未安装，先连接一次即可保存"
            return
        }
        proto.providerConfiguration = providerConfiguration(scope: scope)
        manager.protocolConfiguration = proto
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            errorMessage = "代理地址已改为 \(mode.displayName)，重新连接后生效"
        } catch {
            errorMessage = describe(error)
        }
    }

    /// App Group 是否可用：免费 Apple ID 自签时这一项通常是「否」，
    /// 连带 `proxy.log` 写不进也读不到，扩展日志永远是空的。
    var appGroupAvailable: Bool {
        ConfigStore.containerURL() != nil
    }

    var logLineCount: Int {
        ProxyLog.recentLines(limit: 400).count
    }

    /// 直连测试：App 自己连 5 个网关并发 `CONNECT hydownload.pan.wo.cn:443`，
    /// 完全不经过隧道，所以不依赖网络扩展能力，能单独验证「网关与免流握手」这一段。
    func runGatewayProbe() async {
        isBusy = true
        defer { isBusy = false }
        let policy = GatewayPolicy.cloudPanDirect
        gatewayProbeText = "正在直连 \(policy.servers.count) 个网关（不经隧道）…"
        var results: [GatewayProbeResult] = []
        for endpoint in policy.servers {
            let result = await probe(endpoint: endpoint,
                                     pathHost: policy.pathHost,
                                     port: policy.servers.first?.port ?? 443,
                                     delHost: policy.delHost)
            results.append(result)
        }
        gatewayProbeResults = results
        let ok = results.filter { $0.reachable }.count
        if ok > 0 {
            gatewayProbeText = "\(ok)/\(results.count) 个网关握手成功：\(results.filter { $0.reachable }.map { $0.name }.joined(separator: "、"))"
        } else {
            gatewayProbeText = "\(results.count) 个网关全部失败：要么不在联通网络内，要么网关已下线"
        }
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
                    let request = GatewayHandshake.connectRequest(pathHost: pathHost, port: port, delHost: delHost)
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
        let before = diagnostics?.proxyConnections ?? 0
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

        await refreshDiagnostics()
        let after = diagnostics?.proxyConnections ?? 0
        if after > before {
            selfTestText = "代理已生效：请求前 \(before) 条连接 → 请求后 \(after) 条"
        } else if requestSucceeded {
            selfTestText = "代理没生效：请求成功了，但扩展没收到连接（系统代理未作用到请求上）"
        } else {
            selfTestText = "请求失败：\(failureText)。代理连接数 \(before) → \(after)"
        }
    }

    func clearLog() {
        ProxyLog.clearFile()
        Task { await refreshDiagnostics() }
    }

    /// 诊断为空时的分级提示：区分「隧道没连上」与「连上了但扩展没响应」。
    var diagnosticHint: String {
        switch status {
        case .connected:
            return "隧道已连接，但扩展没返回诊断：可能是刚启动还没就绪，等 2 秒再点「刷新诊断」；若一直为空，说明扩展进程异常退出，请在系统「设置 → 通用 → VPN 与设备管理」里看是否有报错，或删掉旧 VPN 配置后重连。"
        case .connecting, .reasserting, .disconnecting:
            return "隧道正在连接（\(statusText)），等 2 秒再刷新诊断。"
        default:
            return "隧道未连接（当前状态：\(statusText)）。先在首页点「启用隧道」；如果开关自己弹回，说明扩展没被允许启动——免费证书签的包会这样，packet-tunnel-provider 需要付费开发者账号。"
        }
    }

    /// 把 NEVPNError 的裸错误码翻成人话。
    private func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let timeout = error as? TunnelTimeoutError {
            return "\(timeout.label) 超过 \(Int(timeout.seconds)) 秒没有回应：多半是扩展签名与描述文件对不上（app-proxy-provider 缺失时保存配置会卡住或被拒）。确认签名后点「重装 VPN 配置」。"
        }
        if ns.domain == NEVPNErrorDomain {
            switch ns.code {
            case 1: return "配置无效：多半是扩展的描述文件没带 app-proxy-provider 能力，或系统里还留着旧的隧道配置。点「重装 VPN 配置」；仍报这句就是签名缺能力。"
            case 2: return "配置已存在但不可用：点「重装 VPN 配置」删掉重建"
            case 3: return "扩展未启用：设置 → 通用 → VPN 与设备管理 里看是否有报错"
            case 4: return "配置未就绪：描述文件与扩展能力不匹配（需要 app-proxy-provider）"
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
    /// 扩展自身出网自检结果。
    let extProbe: String?
    /// 逐流接管：TCP / UDP 流计数与出口分布。
    let tcpFlows: Int?
    let udpFlows: Int?
    let gatewayFlows: Int?
    let directFlows: Int?
    let failedFlows: Int?
    let uptimeSeconds: Int?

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
            extProbe: nil,
            tcpFlows: nil,
            udpFlows: nil,
            gatewayFlows: nil,
            directFlows: nil,
            failedFlows: nil,
            uptimeSeconds: nil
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

    var summary: String {
        let flag = reachable ? "通" : "不通"
        let code = status.map { "\($0)" } ?? "-"
        return "\(name) \(host) · \(flag)（\(code)，\(milliseconds)ms）· \(detail)"
    }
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
            return .matched
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}
