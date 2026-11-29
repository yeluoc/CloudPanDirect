import Foundation
import NetworkExtension

enum TunnelError: LocalizedError {
    case invalidConfig([String])

    var errorDescription: String? {
        switch self {
        case .invalidConfig(let issues):
            return "配置校验未通过：\n" + issues.joined(separator: "\n")
        }
    }
}

/// 网络扩展入口。负责三件事：
/// 1. 读取与 `svpn.json` 同构的配置；
/// 2. 启动本地 HTTP/HTTPS 代理（规则改写都在这里发生）；
/// 3. 向系统申请隧道网络设置，把代理与 DNS 一并下发给系统。
///
/// 采用「代理接管」而不是「逐包重写」：系统把应用的 HTTP(S) 请求交给本地代理，
/// 代理按 `core.http` / `core.https` 的规则改写请求行与请求头，再发往规则指定的目标。
/// 这样不需要在扩展里自建用户态 TCP 协议栈，稳定性和可维护性都更好。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var proxyServer: LocalProxyServer?
    private var activeConfig: ProxyConfig = .fallback
    private var packetCount = 0
    private var settingsApplied = false
    private var lastErrorText: String?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let config = ConfigStore.load()
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            ProxyLog.error("配置校验失败：\(issues.joined(separator: "; "))")
            completionHandler(TunnelError.invalidConfig(issues))
            return
        }
        activeConfig = config

        let server = LocalProxyServer(config: config)
        do {
            try server.start()
        } catch {
            ProxyLog.error("本地代理启动失败：\(error.localizedDescription)")
            completionHandler(error)
            return
        }
        proxyServer = server

        let settings = makeNetworkSettings(config: config)
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error {
                self.lastErrorText = error.localizedDescription
                ProxyLog.error("隧道设置下发失败：\(error.localizedDescription)")
                self.proxyServer?.stop()
                self.proxyServer = nil
                completionHandler(error)
                return
            }
            self.settingsApplied = true
            self.lastErrorText = nil
            self.startPacketCounter()
            ProxyLog.info("隧道就绪，DNS=\(config.core.dns.server)，代理=\(TunnelConstants.listenHost):\(TunnelConstants.listenPort)，接管模式=\(self.isFullTunnelEnabled)")
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        ProxyLog.info("隧道停止，原因：\(reason.rawValue)")
        proxyServer?.stop()
        proxyServer = nil
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let payload: [String: Any] = [
            "running": proxyServer != nil,
            "listenHost": TunnelConstants.listenHost,
            "listenPort": Int(TunnelConstants.listenPort),
            "dns": activeConfig.core.dns.server,
            "name": activeConfig.name,
            "note": activeConfig.note,
            "packetCount": packetCount,
            "proxyConnections": proxyServer?.connectionCount ?? 0,
            "settingsApplied": settingsApplied,
            "fullTunnel": isFullTunnelEnabled,
            "lastError": lastErrorText ?? ""
        ]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        completionHandler?(data)
    }

    // MARK: - 隧道网络设置

    /// 纯代理模式下不接管 IP 报文，只下发 DNS 与系统代理。
    /// `includedRoutes` 留空、`excludedRoutes` 覆盖默认路由，避免出现「隧道内没有
    /// 转发实现」导致的全网断流。
    private func makeNetworkSettings(config: ProxyConfig) -> NETunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: TunnelConstants.listenHost)

        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        if isFullTunnelEnabled {
            // 接管模式：默认路由进隧道；排除隧道虚拟网段、私有网段、免流目标与 DNS，
            // 避免扩展自己的上游连接被再次捕获造成环路。
            ipv4.includedRoutes = [NEIPv4Route.default()]
            var excluded: [NEIPv4Route] = [
                NEIPv4Route(destinationAddress: "198.18.0.0", subnetMask: "255.254.0.0"),
                NEIPv4Route(destinationAddress: "10.0.0.0", subnetMask: "255.0.0.0"),
                NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0"),
                NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
                NEIPv4Route(destinationAddress: config.core.dns.server, subnetMask: "255.255.255.255")
            ]
            for target in [config.core.https.ip, config.core.http.ip] where !target.isEmpty {
                excluded.append(NEIPv4Route(destinationAddress: target, subnetMask: "255.255.255.255"))
            }
            ipv4.excludedRoutes = excluded
        } else {
            // 代理模式：不接管任何 IP 报文，只依赖系统代理设置，不影响其它 App 上网。
            ipv4.includedRoutes = []
            ipv4.excludedRoutes = [NEIPv4Route.default()]
        }
        settings.ipv4Settings = ipv4

        settings.dnsSettings = NEDNSSettings(servers: [config.core.dns.server])
        settings.mtu = 1500

        let proxy = NEProxySettings()
        proxy.httpEnabled = true
        proxy.httpServer = NEProxyServer(
            address: TunnelConstants.listenHost,
            port: Int(TunnelConstants.listenPort)
        )
        proxy.httpsEnabled = true
        proxy.httpsServer = NEProxyServer(
            address: TunnelConstants.listenHost,
            port: Int(TunnelConstants.listenPort)
        )
        settings.proxySettings = proxy

        return settings
    }

    /// 接管模式开关由 App 写进 providerConfiguration，默认关闭。
    private var isFullTunnelEnabled: Bool {
        let proto = protocolConfiguration as? NETunnelProviderProtocol
        return (proto?.providerConfiguration?[TunnelConstants.fullTunnelKey] as? Bool) ?? false
    }

    /// 统计进入隧道的 IP 包数量：数字为 0 就说明流量根本没被接管。
    private func startPacketCounter() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            let before = packetCount
            packetCount += packets.count
            if before / 50 != packetCount / 50 {
                ProxyLog.info("隧道已收到 \(packetCount) 个 IP 包")
            }
            startPacketCounter()
        }
    }
}