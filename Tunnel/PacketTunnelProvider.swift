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
/// v5 的关键改变：**隧道永不接管 IP 路由**。v4 提供过一个「默认路由进隧道」的开关，
/// 但这个扩展里没有用户态 TCP/IP 栈，`packetFlow` 只读不写，接管的包会被直接丢掉；
/// 更糟的是扩展自己发起的上游连接也会被默认路由捕获，于是连走系统代理的流量一起死，
/// 表现为「一开接管模式就全网没网」。现在接管能力改为作用在代理层：
/// 只调整系统代理的作用范围（仅规则域名 / 全部网页流量），路由始终不碰。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var proxyServer: LocalProxyServer?
    private var activeConfig: ProxyConfig = .fallback
    private var packetCount = 0
    private var settingsApplied = false
    private var lastErrorText: String?
    private var scope: ProxyScope = .matched
    private var proxyAddressInUse = TunnelConstants.listenHost
    private var gatewayPolicy: GatewayPolicy?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let config = ConfigStore.load()
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            ProxyLog.error("配置校验失败：\(issues.joined(separator: "; "))")
            completionHandler(TunnelError.invalidConfig(issues))
            return
        }
        activeConfig = config
        scope = scopeFromProvider
        gatewayPolicy = gatewayEnabledFromProvider ? ConfigStore.loadGateway() : nil
        if let gatewayPolicy {
            ProxyLog.info("免流出口：\(gatewayPolicy.name)（\(gatewayPolicy.servers.count) 个网关，CONNECT \(gatewayPolicy.pathHost)）")
        } else {
            ProxyLog.info("免流出口：未启用网关，走 svpn.json 改头直连")
        }

        let finish = CompletionOnce(completionHandler)
        let server = LocalProxyServer(config: config, gateway: gatewayPolicy)

        server.start { [weak self] ok in
            guard let self else {
                finish.call(nil)
                return
            }
            guard ok else {
                let error = ProxyServerError.listenerFailed
                self.lastErrorText = "本地代理端口 \(TunnelConstants.listenPort) 监听失败"
                ProxyLog.error("本地代理启动失败：127.0.0.1:\(TunnelConstants.listenPort)")
                finish.call(error)
                return
            }
            self.proxyServer = server

            self.applySettings(proxyHost: TunnelConstants.listenHost) { error in
                if let error {
                    self.lastErrorText = error.localizedDescription
                    ProxyLog.error("隧道设置下发失败：\(error.localizedDescription)")
                    server.stop()
                    self.proxyServer = nil
                    finish.call(error)
                    return
                }
                self.startPacketCounter()

                // 隧道地址此时已存在。能绑上就把它换成代理地址：个别系统版本对
                // 127.0.0.1 作为代理服务地址的处理不一致，换成隧道自身地址更稳。
                server.bindTunnelAddress { alt in
                    guard alt else {
                        ProxyLog.info("隧道地址 \(TunnelConstants.tunnelAddress) 不可监听，代理继续使用 127.0.0.1")
                        self.logReady()
                        finish.call(nil)
                        return
                    }
                    self.applySettings(proxyHost: TunnelConstants.tunnelAddress) { second in
                        if let second {
                            ProxyLog.error("改用隧道地址下发失败，回落 127.0.0.1：\(second.localizedDescription)")
                        }
                        self.logReady()
                        finish.call(nil)
                    }
                }
            }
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
            "listenHost": proxyAddressInUse,
            "listenPort": Int(TunnelConstants.listenPort),
            "dns": activeConfig.core.dns.server,
            "name": activeConfig.name,
            "note": activeConfig.note,
            "packetCount": packetCount,
            "proxyConnections": proxyServer?.connectionCount ?? 0,
            "settingsApplied": settingsApplied,
            "fullTunnel": false,
            "scope": scope.rawValue,
            "matchHosts": activeConfig.matchHosts,
            "boundHosts": proxyServer?.boundHosts ?? [],
            "gatewayEnabled": gatewayPolicy != nil,
            "gatewayName": gatewayPolicy?.name ?? "",
            "gatewayPathHost": gatewayPolicy?.pathHost ?? "",
            "gatewayServers": gatewayPolicy?.servers.map(\.name) ?? [],
            "activeGateway": proxyServer?.activeGatewayName ?? "",
            "recentLog": ProxyLog.recentLines(limit: 30),
            "lastError": lastErrorText ?? ""
        ]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        completionHandler?(data)
    }

    // MARK: - 隧道网络设置

    /// 路由永远不接管：`includedRoutes` 空、`excludedRoutes` 收掉默认路由。
    /// 代理设置单独下发，作用范围由 `scope` 决定。
    private func makeNetworkSettings(config: ProxyConfig, scope: ProxyScope, proxyHost: String) -> NETunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: TunnelConstants.tunnelAddress)

        let ipv4 = NEIPv4Settings(addresses: [TunnelConstants.tunnelAddress], subnetMasks: ["255.255.0.0"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        settings.dnsSettings = NEDNSSettings(servers: [config.core.dns.server])
        settings.mtu = 1500

        let proxy = NEProxySettings()
        proxy.httpEnabled = true
        proxy.httpServer = NEProxyServer(address: proxyHost, port: Int(TunnelConstants.listenPort))
        proxy.httpsEnabled = true
        proxy.httpsServer = NEProxyServer(address: proxyHost, port: Int(TunnelConstants.listenPort))
        proxy.exceptionList = ["localhost", "127.0.0.1", "*.local"]

        switch scope {
        case .all:
            proxy.matchDomains = []
        case .matched:
            // 只把规则点名的域名交给代理；没有可匹配域名时同样留空，
            // 代理层会对未命中规则的请求直连透传，因此不会断网。
            proxy.matchDomains = config.matchHosts
        }
        settings.proxySettings = proxy

        return settings
    }

    private func applySettings(proxyHost: String, completion: @escaping (Error?) -> Void) {
        let settings = makeNetworkSettings(config: activeConfig, scope: scope, proxyHost: proxyHost)
        setTunnelNetworkSettings(settings) { error in
            if error == nil {
                self.proxyAddressInUse = proxyHost
                self.settingsApplied = true
                self.lastErrorText = nil
            } else {
                self.settingsApplied = false
                self.lastErrorText = error?.localizedDescription
            }
            completion(error)
        }
    }

    private func logReady() {
        let gatewayText = gatewayPolicy.map { "\($0.name)/\($0.servers.count)个网关" } ?? "未启用"
        ProxyLog.info("隧道就绪：代理=\(proxyAddressInUse):\(TunnelConstants.listenPort)，范围=\(scope.displayName)，DNS=\(activeConfig.core.dns.server)，改写域名=\(activeConfig.matchHosts.joined(separator: ","))，免流出口=\(gatewayText)")
    }

    /// 代理范围由 App 写进 providerConfiguration；兼容 v4 的旧布尔键。
    private var scopeFromProvider: ProxyScope {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let raw = dict?[TunnelConstants.proxyScopeKey], let value = ProxyScope.decode(raw) {
            return value
        }
        if let legacy = dict?[TunnelConstants.fullTunnelKey], let value = ProxyScope.decode(legacy) {
            return value
        }
        return .matched
    }

    /// 是否启用免流网关，由 App 写进 providerConfiguration，默认开。
    private var gatewayEnabledFromProvider: Bool {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let value = dict?[TunnelConstants.gatewayEnabledKey] as? Bool {
            return value
        }
        return true
    }

    /// 兜底计数：正常情况下永远是 0（没有任何路由进隧道）。
    /// 一旦非 0，说明有别的东西把流量塞进了隧道，那才是断网的来源。
    private func startPacketCounter() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.packetCount += packets.count
            if self.packetCount <= 200 {
                ProxyLog.error("隧道收到 \(self.packetCount) 个 IP 包：路由本不该接管流量")
            }
            self.startPacketCounter()
        }
    }
}

/// `startTunnel` 的 completionHandler 只能调用一次，这里做一次性保护。
final class CompletionOnce {
    private let handler: (Error?) -> Void
    private let lock = NSLock()
    private var done = false

    init(_ handler: @escaping (Error?) -> Void) {
        self.handler = handler
    }

    func call(_ error: Error?) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        handler(error)
    }
}
