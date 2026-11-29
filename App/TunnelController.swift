import Foundation
import NetworkExtension

/// App 侧对隧道的控制：安装/更新 VPN 配置、启动与停止、观察连接状态。
@MainActor
final class TunnelController: ObservableObject {

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var config: ProxyConfig
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?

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
            errorMessage = error.localizedDescription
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
        proto.providerConfiguration = [TunnelConstants.providerConfigKey: TunnelConstants.configFileName]

        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = proto
        manager.localizedDescription = config.name
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        return manager
    }
}