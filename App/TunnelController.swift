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
    @Published private(set) var fullTunnelEnabled: Bool = FullTunnelPreference.enabled

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    init() {
        config = ConfigStore.load()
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
        proto.serverAddress = TunnelConstants.listenHost
        proto.providerConfiguration = [
            TunnelConstants.providerConfigKey: TunnelConstants.configFileName,
            TunnelConstants.fullTunnelKey: FullTunnelPreference.enabled
        ]

        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = proto
        manager.localizedDescription = config.name
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        return manager
    }

    // MARK: - 接管模式

    func applyFullTunnel(_ enabled: Bool) async {
        FullTunnelPreference.enabled = enabled
        fullTunnelEnabled = enabled
        guard let manager, let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            errorMessage = "配置尚未安装，先连接一次即可保存"
            return
        }
        proto.providerConfiguration = [
            TunnelConstants.providerConfigKey: TunnelConstants.configFileName,
            TunnelConstants.fullTunnelKey: enabled
        ]
        manager.protocolConfiguration = proto
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            errorMessage = enabled
                ? "已切到接管模式，重新连接后生效（不走代理的 App 会断网）"
                : "已关闭接管模式，重新连接后生效"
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
}

enum FullTunnelPreference {
    private static let key = "fullTunnelEnabled"
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}