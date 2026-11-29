import Foundation
import Network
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
/// 2. 启动本地 HTTP/HTTPS 代理（规则改写与免流网关握手都在这里发生）；
/// 3. 向系统申请隧道网络设置，把代理与 DNS 一并下发给系统。
///
/// 两条硬规则：
/// - **永不接管 IP 路由**（`includedRoutes` 空、默认路由收进 `excludedRoutes`）。
///   扩展里没有用户态 TCP/IP 栈，接管只会把包丢进黑洞，还会连带把扩展自己的
///   上游连接一起吸进去，表现就是「一开就全网没网」。
/// - **`startTunnel` 必须尽快回调**。iOS 对扩展启动有时间上限，超时会被直接杀掉，
///   App 侧看到的就是「隧道未连接或扩展未响应」。所以代理没起来、设置下发失败都
///   不能让回调悬空；外部再挂一个看门狗兜底。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var proxyServer: LocalProxyServer?
    private var activeConfig: ProxyConfig = .fallback
    private var packetCount = 0
    private var settingsApplied = false
    private var lastErrorText: String?
    private var scope: ProxyScope = .matched
    private var proxyAddressInUse = TunnelConstants.listenHost
    private var gatewayPolicy: GatewayPolicy?
    private var addressMode: ProxyAddressMode = .loopback

    /// 启动阶段的看门狗：到点无论如何先让隧道就绪，避免扩展被系统判超时。
    private static let startupDeadline: TimeInterval = 6

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let finish = CompletionOnce(completionHandler)
        let watchdog = DispatchWorkItem {
            ProxyLog.error("启动超过 \(Int(Self.startupDeadline)) 秒，先让隧道就绪（代理可能未就绪）")
            finish.call(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startupDeadline, execute: watchdog)

        let config = ConfigStore.load()
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            ProxyLog.error("配置校验失败：\(issues.joined(separator: "; "))")
            watchdog.cancel()
            finish.call(TunnelError.invalidConfig(issues))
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

        let server = LocalProxyServer(config: config, gateway: gatewayPolicy, gatewayForAll: scope == .all)
        proxyServer = server

        server.start { [weak self] ok in
            guard let self else {
                watchdog.cancel()
                finish.call(nil)
                return
            }
            if !ok {
                self.lastErrorText = "本地代理端口 \(TunnelConstants.listenPort) 未就绪"
                ProxyLog.error("本地代理未就绪，隧道照常启动，稍后可重连再试")
            }

            self.addressMode = self.addressModeFromProvider
        self.applySettings(proxyHost: self.addressMode.proxyHost) { error in
                watchdog.cancel()
                if error == nil {
                    self.warmUpGateway()
                }
                if let error {
                    self.lastErrorText = error.localizedDescription
                    ProxyLog.error("隧道设置下发失败：\(error.localizedDescription)")
                    finish.call(error)
                    return
                }
                self.startPacketCounter()
                self.logReady(proxyReady: ok)
                finish.call(nil)

                // 启动完成后再绑定隧道地址：tunnel 模式下代理就指着它，绑不上必须回退 loopback 重下发。
                server.bindTunnelAddress { alt in
                    switch (self.addressMode, alt) {
                    case (.tunnel, true):
                        ProxyLog.info("代理地址 \(TunnelConstants.tunnelAddress) 已就绪，路由含该地址 /32")
                    case (.tunnel, false):
                        ProxyLog.error("隧道地址绑定失败，回退 \(TunnelConstants.listenHost) 并重下发设置")
                        self.addressMode = .loopback
                        self.applySettings(proxyHost: TunnelConstants.listenHost) { fallbackError in
                            if let fallbackError {
                                ProxyLog.error("回退下发也失败：\(fallbackError.localizedDescription)")
                            } else {
                                ProxyLog.info("已回退 \(TunnelConstants.listenHost):\(TunnelConstants.listenPort)")
                            }
                        }
                    case (.loopback, true):
                        ProxyLog.info("隧道地址 \(TunnelConstants.tunnelAddress) 可监听（当前设置用 \(TunnelConstants.listenHost)）")
                    case (.loopback, false):
                        ProxyLog.info("隧道地址 \(TunnelConstants.tunnelAddress) 不可监听，保持 \(TunnelConstants.listenHost)")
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
            "running": true,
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
            "proxyAddressMode": addressMode.rawValue,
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

    // MARK: - 网关预热

    /// 隧道一起来就先跟网关握一次手：让「当前网关」不再显示「尚未建立隧道」，
    /// 顺便把延迟记进日志。失败不影响隧道，只是这一行显示没建起来。
    private func warmUpGateway() {
        guard let policy = gatewayPolicy, let endpoint = policy.servers.first else { return }
        guard let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
        let started = Date()
        var finished = false
        let queue = DispatchQueue(label: "com.zaka.baidudirect.warmup")

        func finish(_ ok: Bool, _ note: String) {
            guard !finished else { return }
            finished = true
            connection.cancel()
            ProxyLog.info("网关预热 \(endpoint.name)：\(note)")
            if ok { self.proxyServer?.markActiveGateway(endpoint.name) }
        }

        queue.asyncAfter(deadline: .now() + 8) { finish(false, "8 秒无响应") }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let handshake = "CONNECT \(policy.pathHost):443 HTTP/1.1\r\n\r\n"
                connection.send(content: Data(handshake.utf8), completion: .contentProcessed { error in
                    if error != nil { finish(false, "握手发送失败"); return }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                        guard let data, error == nil else { finish(false, "没有应答"); return }
                        let text = String(decoding: data, as: UTF8.self)
                        let ms = Int(Date().timeIntervalSince(started) * 1000)
                        if text.contains(" 200 ") {
                            finish(true, "200（\(ms)ms）")
                        } else {
                            let line = text.split(separator: "\r\n").first.map(String.init) ?? "?"
                            finish(false, "非 200：\(line)")
                        }
                    }
                })
            case .failed(let error):
                finish(false, "连接失败 \(error.localizedDescription)")
            case .waiting(let error):
                finish(false, "等待中 \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: - 隧道网络设置

    /// 路由永远不接管：`includedRoutes` 空、`excludedRoutes` 收掉默认路由。
    /// 代理设置单独下发，作用范围由 `scope` 决定。
    private func makeNetworkSettings(config: ProxyConfig,
                                     scope: ProxyScope,
                                     proxyHost: String,
                                     mode: ProxyAddressMode) -> NETunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: TunnelConstants.tunnelAddress)

        let ipv4 = NEIPv4Settings(addresses: [TunnelConstants.tunnelAddress], subnetMasks: ["255.255.0.0"])
        switch mode {
        case .loopback:
            ipv4.includedRoutes = []
        case .tunnel:
            // 只把代理自身的地址纳入隧道，其它流量一律不进：
            // 系统只有在「目标属于隧道路由」时才会把这份 proxySettings 应用到连接上，
            // 而发往接口地址的包由内核本地投递，不会进 packetFlow，也就不会形成黑洞。
            ipv4.includedRoutes = [NEIPv4Route(destinationAddress: TunnelConstants.tunnelAddress,
                                              subnetMask: "255.255.255.255")]
        }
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
            // 关键：matchDomains 保持 nil（= 所有域名都走代理）。
            // 早先赋的是空数组，按 Apple 文档那是「没有任何域名匹配」，
            // 于是系统代理形同虚设：请求成功、扩展一条连接都收不到（22:20 截图就是这个现象）。
            break
        case .matched:
            // 只把规则点名的域名交给代理；空列表时同样留空，代理层对未命中请求直连透传。
            proxy.matchDomains = config.matchHosts
        }
        settings.proxySettings = proxy

        return settings
    }

    private func applySettings(proxyHost: String, completion: @escaping (Error?) -> Void) {
        let settings = makeNetworkSettings(config: activeConfig, scope: scope, proxyHost: proxyHost, mode: addressMode)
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

    private func logReady(proxyReady: Bool) {
        let gatewayText = gatewayPolicy.map { "\($0.name)/\($0.servers.count)个网关" } ?? "未启用"
        ProxyLog.info("隧道就绪：代理=\(proxyAddressInUse):\(TunnelConstants.listenPort)（\(proxyReady ? "已监听" : "未就绪"))，走法=\(addressMode.rawValue)，范围=\(scope.displayName)，DNS=\(activeConfig.core.dns.server)，改写域名=\(activeConfig.matchHosts.joined(separator: ","))，免流出口=\(gatewayText)")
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

    /// 代理地址走法，由 App 写进 providerConfiguration，默认 loopback。
    private var addressModeFromProvider: ProxyAddressMode {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let raw = dict?[TunnelConstants.proxyAddressModeKey],
           let value = ProxyAddressMode.decode(raw) {
            return value
        }
        return .loopback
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
