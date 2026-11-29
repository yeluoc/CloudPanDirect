import Foundation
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
    @Published private(set) var selfTestText: String?

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    init() {
        config = ConfigStore.load()
        gatewayEnabled = GatewayPreference.enabled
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
                ? "已切换为「全部网页流量」，重新连接后生效。路由不会被接管，未命中规则的请求直连。"
                : "已切换为「仅规则域名」，重新连接后生效。其它 App 完全不受影响。"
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

    // MARK: - 诊断

    func refreshDiagnostics() async {
        guard let manager, let session = manager.connection as? NETunnelProviderSession else {
            diagnostics = nil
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
            if let response, !response.isEmpty {
                diagnostics = try JSONDecoder().decode(TunnelDiagnostics.self, from: response)
            } else {
                diagnostics = nil
            }
        } catch {
            diagnostics = nil
            errorMessage = describe(error)
        }
    }

    /// 自检：发一个走系统网络的请求，再看扩展的代理连接数有没有涨。
    /// 涨了 = 系统代理确实作用到了请求上；没涨 = 请求绕过了代理。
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
