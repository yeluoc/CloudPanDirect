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
/// v20 的两条硬结论（都是被真机截图逼出来的）：
/// - **代理设置只对「走隧道」的流量生效**。`NEProxySettings` 挂在隧道路径上，
///   `includedRoutes` 为空时流量根本不走隧道，系统就不会去看这份代理配置——
///   表现就是设置下发成功、代理连接数永远 0、日志永远空。所以必须接管默认路由。
/// - **接管默认路由就必须守住代理**：TCP 全交给本地代理（127.0.0.1），
///   凡是绕过代理跑进隧道的 HTTP(S) SYN，都是会被丢掉的包（黑洞信号）。
///   扩展里没有用户态 TCP/IP 栈，所以挂一个泄漏看门狗：一旦发现隧道里出现发往
///   80/443 的 TCP SYN、而代理一条连接都没收到，就立刻回退成「不接管路由」，
///   让设备照常上网，并把这件事写进诊断。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var proxyServer: LocalProxyServer?
    private var activeConfig: ProxyConfig = .fallback
    private var packetCount = 0
    private var webSynCount = 0
    /// 隧道里收到的 UDP 包数，用来解释「App 下载/语音没网」。
    private var udpPacketCount = 0
    /// 用户态转发器：接管默认路由后，非系统代理的流量交给它，不再丢。
    private var forwarder: USForwarder?
    private var settingsApplied = false
    private var lastErrorText: String?
    private var scope: ProxyScope = .matched
    private var proxyAddressInUse = TunnelConstants.listenHost
    private var gatewayPolicy: GatewayPolicy?
    /// v88：当前方案，决定读哪一份直连名单（云盘/反诈/百度）。
    private var allowlistKind: ProxyProfileKind = .pan
    /// 是否正在接管默认路由。看门狗回退后置 false。
    private var routingEnabled = true
    /// 是否因「代理没被采纳」而自动回退过。
    private var autoReverted = false
    /// 扩展自身的出网自检结果（接管路由时扩展的 socket 是否还能出去）。
    private var extProbeText = "未测"
    /// 扩展侧网关探测：白名单域名 vs 真实目标 的裸 CONNECT 状态。
    private var gatewayProbeText = "未测"
    private var watchdogTimer: DispatchSourceTimer?

    /// 启动阶段的看门狗：到点无论如何先让隧道就绪，避免扩展被系统判超时。
    private static let startupDeadline: TimeInterval = 6
    /// 泄漏看门狗的检查周期。
    private static let leakCheckInterval: TimeInterval = 3
    /// 判定的容忍度：给代理一点时间收连接，别抢跑。
    private static let leakGraceSeconds: TimeInterval = 5
    /// 隧道里出现多少个「发往网页端口」的 SYN 才算代理没被采纳。
    private static let leakSynThreshold = 2

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let finish = CompletionOnce(completionHandler)
        let watchdog = DispatchWorkItem {
            ProxyLog.error("启动超过 \(Int(Self.startupDeadline)) 秒，先让隧道就绪（代理可能未就绪）")
            finish.call(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startupDeadline, execute: watchdog)

        // v80：App 内联下发的配置优先（App Group 拿不到时，这是唯一能读到配置的路径）。
        let config = inlineConfig() ?? ConfigStore.load()
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            ProxyLog.error("配置校验失败：\(issues.joined(separator: "; "))")
            watchdog.cancel()
            finish.call(TunnelError.invalidConfig(issues))
            return
        }
        activeConfig = config
        scope = scopeFromProvider
        routingEnabled = routingFromProvider
        // v88：记住当前方案——直连名单按方案分三份，代理路径与用户态栈都要读对那一份。
        // v99：优先用 App 随 providerConfiguration 下发的方案。App Group 写不进去时
        // （签名未带该授权 / 重装换签名），`ProfileStore.load()` 会静默退回云盘默认值，
        // 反诈与百度就都按云盘配置和云盘网关跑——这正是「切了方案没变」的根因。
        let profile = inlineProfile() ?? ProfileStore.load()
        allowlistKind = profile.kind
        // v95：App Group 写不进去时，网关列表与「本次要用哪条出口」都由 App 随 providerConfiguration 下发。
        gatewayPolicy = gatewayEnabledFromProvider
            ? (inlineGatewayPolicy(profile) ?? ConfigStore.loadGateway(profile))
            : nil
        if var policy = gatewayPolicy, let host = preferredGatewayHostFromProvider, !host.isEmpty {
            policy.preferredHost = host
            gatewayPolicy = policy
        }
        if let gatewayPolicy {
            ProxyLog.info("免流出口：\(gatewayPolicy.name)（\(gatewayPolicy.servers.count) 个网关，免流身份 \(gatewayPolicy.identityText)）")
        } else {
            ProxyLog.info("免流出口：未启用网关，走 svpn.json 改头直连")
        }

        let server = LocalProxyServer(config: config, gateway: gatewayPolicy,
                                      gatewayForAll: scope == .all, allowlistKind: profile.kind)
        proxyServer = server

        // 代理地址固定用 127.0.0.1：loopback 不参与路由，任何时刻都能连上；
        // 隧道地址 198.18.0.1 在接管默认路由后反而会被路由进隧道，投递不到监听端口。
        // v102u：删掉从未生效的 ProxyAddressMode（App 侧无入口、这里硬编码 loopback）。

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
            self.applySettings(proxyHost: TunnelConstants.listenHost) { error in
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
                let forwarder = USForwarder(gateway: self.gatewayEnabledFromProvider ? self.gatewayPolicy : nil,
                                           allowlistKind: self.allowlistKind) { [weak self] packets in
                    guard let self, !packets.isEmpty else { return }
                    self.packetFlow.writePackets(packets, withProtocols: packets.map { _ in NSNumber(value: AF_INET) })
                }
                forwarder.start()
                self.forwarder = forwarder
                self.startPacketCounter()
                self.startLeakWatchdog()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    self.probeOutbound()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                    self.probeGatewaySides()
                }
                self.logReady(proxyReady: ok)
                finish.call(nil)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        ProxyLog.info("隧道停止，原因：\(reason.rawValue)")
        watchdogTimer?.cancel()
        watchdogTimer = nil
        proxyServer?.stop()
        proxyServer = nil
        forwarder?.stop()
        forwarder = nil
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        if let text = String(data: messageData, encoding: .utf8), text == "resetTraffic" {
            TrafficMeter.shared.reset()
            ProxyLog.info("流量计数已清零")
            completionHandler?(Data("ok".utf8))
            return
        }
        // 图表用：只回 4 个计数 + 起始时间，1 秒一次也不会拖慢扩展。
        // v99：扩展日志。App Group 不可写时日志文件在扩展侧写不出来 / App 读不到，
        // 这条命令是「查看当前日志」与「代理日志」唯一还能看到扩展动作的通道。
        // v101（评审 MAJOR）：清空日志要连扩展的内存缓冲一起清。v99 起「查看当前日志」优先问扩展，
        // 只清文件的话，界面点完「清空」立刻又把扩展里的旧日志拉回来，看着像没生效。
        if let text = String(data: messageData, encoding: .utf8), text == "clearLog" {
            ProxyLog.clearFile()
            completionHandler?(Data("ok".utf8))
            return
        }
        if let text = String(data: messageData, encoding: .utf8), text == "log" {
            let lines = ProxyLog.recentLines(limit: 2000)
            completionHandler?(try? JSONSerialization.data(withJSONObject: lines))
            return
        }
        if let text = String(data: messageData, encoding: .utf8), text == "traffic" {
            let meter = TrafficMeter.shared
            let payload: [String: Any] = [
                "gateway": meter.gatewayBytes,
                "direct": meter.directBytes,
                "proxyGateway": meter.proxyGateway,
                "stackGateway": meter.stackGateway,
                "uptime": Int(Date().timeIntervalSince(meter.startedAt))
            ]
            completionHandler?(try? JSONSerialization.data(withJSONObject: payload))
            return
        }
        let traffic = TrafficMeter.shared
        let slot = GatewaySlot.shared.snapshot()
        // v102u：用户态栈计数在它自己的串行队列上读写，诊断读取统一走快照，不再跨线程读。
        let us = forwarder?.stats
        let payload: [String: Any] = [
            "running": true,
            "listenHost": proxyAddressInUse,
            "listenPort": Int(TunnelConstants.listenPort),
            "dns": activeConfig.core.dns.server,
            "name": activeConfig.name,
            "note": activeConfig.note,
            "packetCount": packetCount,
            "proxyConnections": proxyServer?.connectionCountSnapshot ?? 0,
            "settingsApplied": settingsApplied,
            "fullTunnel": routingEnabled,
            "extProbe": extProbeText,
            "gatewayProbe": gatewayProbeText,
            "gatewaySlot": proxyServer?.gatewaySlotText ?? "未就绪",
            "gatewaySlotUsed": slot.count,
            "gatewaySlotLimit": slot.capacity,
            "gatewaySlotOverflow": slot.oversubscribed,
            "gatewayExits": proxyServer?.gatewayExitsText ?? "未就绪",
            "webSynLeaked": webSynCount,
            "udpPackets": udpPacketCount,
            "usTcp": us?.tcpOpened ?? 0,
            "usUdp": us?.udpForwarded ?? 0,
            "usDropped": us?.dropped ?? 0,
            "usGwTcp": us?.gwTcp ?? 0,
            "usGwFail": us?.gwTcpFail ?? 0,
            "usDirect": us?.directTcp ?? 0,
            "usIpTunnel": us?.ipTunnel ?? 0,
            "usQuicDropped": us?.quicDropped ?? 0,
            "udpPendingDropped": us?.udpPendingDropped ?? 0,
            "trafficGateway": traffic.gatewayBytes,
            "trafficDirect": traffic.directBytes,
            "trafficProxyGw": traffic.proxyGateway,
            "trafficStackGw": traffic.stackGateway,
            "scope": scope.rawValue,
            "matchHosts": activeConfig.matchHosts,
            "boundHosts": proxyServer?.boundHosts ?? [],
            "gatewayEnabled": gatewayPolicy != nil,
            "gatewayName": gatewayPolicy?.name ?? "",
            "gatewayPathHost": gatewayPolicy?.pathHost ?? "",
            "gatewayServers": gatewayPolicy?.servers.map(\.name) ?? [],
            "activeGateway": proxyServer?.activeGatewayName ?? "",
            // v95：IP 直接来自握手成功的那条，不再按名字反查（同名网关会对错）。
            "activeGatewayHost": proxyServer?.activeGatewayHost ?? "",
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
        guard let policy = gatewayPolicy, let endpoint = policy.orderedServers.first else { return }
        guard (1...65535).contains(endpoint.port),
              let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
        let started = Date()
        var finished = false
        let queue = DispatchQueue(label: "com.zaka.baidudirect.warmup")

        func finish(_ ok: Bool, _ note: String) {
            guard !finished else { return }
            finished = true
            connection.cancel()
            ProxyLog.info("网关预热 \(endpoint.name)：\(note)")
            if ok { self.proxyServer?.markActiveGateway(endpoint.name, host: endpoint.host) }
        }

        queue.asyncAfter(deadline: .now() + 8) { finish(false, "8 秒无响应") }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                // v102u：统一走 GatewayHandshake，百度直连的固定头（Host/X-T5-Auth）与 delHost 才不会被漏掉。
                let target = policy.pathHost.isEmpty ? "www.baidu.com" : policy.pathHost
                let handshake = GatewayHandshake.connectRequest(host: target, port: 443,
                                                                suffix: policy.activeSuffix,
                                                                delHost: policy.delHost,
                                                                identityHeaders: policy.identityHeaders)
                connection.send(content: handshake, completion: .contentProcessed { error in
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

    /// 接管默认路由 + 全域名代理。差别只在「哪些 CONNECT 交给免流网关」由 `scope` 决定：
    /// `.all` 全走网关，`.matched` 只有规则域名走网关、其余由代理直连。
    private func makeNetworkSettings(config: ProxyConfig,
                                     proxyHost: String,
                                     routing: Bool) -> NETunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: TunnelConstants.tunnelAddress)

        let ipv4 = NEIPv4Settings(addresses: [TunnelConstants.tunnelAddress], subnetMasks: ["255.255.0.0"])
        if routing {
            // 关键：代理设置挂在隧道路径上，不接管路由就永远收不到连接。
            ipv4.includedRoutes = [NEIPv4Route.default()]
            // DNS 单独排除：UDP 查询没法经代理转出去，留在隧道里会被丢掉。
            ipv4.excludedRoutes = [NEIPv4Route(destinationAddress: config.core.dns.server,
                                              subnetMask: "255.255.255.255")]
        } else {
            ipv4.includedRoutes = []
            ipv4.excludedRoutes = [NEIPv4Route.default()]
        }
        settings.ipv4Settings = ipv4

        settings.dnsSettings = NEDNSSettings(servers: [config.core.dns.server])
        settings.mtu = 1500

        let proxy = NEProxySettings()
        proxy.httpEnabled = true
        proxy.httpServer = NEProxyServer(address: proxyHost, port: Int(TunnelConstants.listenPort))
        proxy.httpsEnabled = true
        proxy.httpsServer = NEProxyServer(address: proxyHost, port: Int(TunnelConstants.listenPort))
        proxy.exceptionList = ["localhost", "127.0.0.1", "*.local"]
        // 两种范围都代理全部域名（matchDomains 保持 nil）。早期把它设成空数组，
        // 按 Apple 文档那是「没有任何域名匹配」，等于把代理关掉了。
        settings.proxySettings = proxy

        return settings
    }

    private func applySettings(proxyHost: String, completion: @escaping (Error?) -> Void) {
        let settings = makeNetworkSettings(config: activeConfig,
                                           proxyHost: proxyHost,
                                           routing: routingEnabled)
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
        let routeText = routingEnabled ? "接管默认路由" : "不接管路由"
        ProxyLog.info("隧道就绪：代理=\(proxyAddressInUse):\(TunnelConstants.listenPort)（\(proxyReady ? "已监听" : "未就绪"))，\(routeText)，范围=\(scope.displayName)，DNS=\(activeConfig.core.dns.server)，改写域名=\(activeConfig.matchHosts.joined(separator: ","))，免流出口=\(gatewayText)")
    }

    /// 是否接管默认路由：App 显式写入优先；老版本没写这个键时按「范围=全部」推断。
    private var routingFromProvider: Bool {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let value = dict?[TunnelConstants.routingKey] as? Bool {
            return value
        }
        return scopeFromProvider == .all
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
    /// v80：providerConfiguration 里内联的配置 JSON。
    private var preferredGatewayHostFromProvider: String? {
        (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration?[TunnelConstants.preferredGatewayHostKey] as? String
    }

    /// v95：网关策略随 providerConfiguration 内联下发，App Group 不可用时也能用用户改过的网关。
    private func inlineGatewayPolicy(_ profile: ProxyProfile) -> GatewayPolicy? {
        guard let dictionary = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let text = dictionary[TunnelConstants.gatewayTextKey] as? String,
              let data = text.data(using: .utf8),
              var policy = try? JSONDecoder().decode(GatewayPolicy.self, from: data),
              !policy.servers.isEmpty else { return nil }
        // 名称 / 后缀 / del_host 一律以当前方案为准，避免旧文件串味。
        let template = profile.defaultPolicy
        policy.pathHost = template.pathHost
        policy.name = template.name
        policy.note = template.note
        policy.suffixHosts = template.suffixHosts
        policy.delHost = template.delHost
        // v102u：百度直连的固定请求头也必须以方案模板为准，避免旧存档/内存参数缺失时走错身份。
        policy.identityHeaders = template.identityHeaders
        ProxyLog.info("网关来源：App 下发（内联，\(policy.servers.count) 条）")
        return policy
    }

    private func inlineConfig() -> ProxyConfig? {
        guard let dictionary = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let text = dictionary[TunnelConstants.configTextKey] as? String,
              let data = text.data(using: .utf8),
              let config = ConfigStore.decode(data),
              config.validationIssues().isEmpty else {
            return nil
        }
        ProxyLog.info("配置来源：App 下发（内联）")
        return config
    }

    /// v99：App 下发的当前方案（kind + 反诈 A/B 变体与后缀）。
    private func inlineProfile() -> ProxyProfile? {
        guard let dictionary = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let text = dictionary[TunnelConstants.profileTextKey] as? String,
              let data = text.data(using: .utf8),
              let profile = try? JSONDecoder().decode(ProxyProfile.self, from: data) else {
            return nil
        }
        return profile
    }

    private var gatewayEnabledFromProvider: Bool {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let value = dict?[TunnelConstants.gatewayEnabledKey] as? Bool {
            return value
        }
        return true
    }

    // MARK: - 包计数与泄漏看门狗
    /// 扩展自身的出网自检：接管路由后，扩展的 socket 是否还能出去。
    /// 若这里失败而系统代理又没接到连接，说明扩展自己的连接也被吸进了隧道（环），
    /// 那就是「一开就没网」的另一种成因，必须立刻回退。
    /// 扩展侧探测：同一网关分别对「白名单域名」和「真实目标」发裸 CONNECT，
    /// 用来判定网关到底肯不肯承载非云盘流量。
    /// 必须在扩展里测：隧道接管默认路由后，App 进程的裸 TCP 会被隧道吞掉，测不出来。
    private func probeGatewaySides() {
        guard let policy = gatewayPolicy, let endpoint = policy.orderedServers.first else {
            gatewayProbeText = "未启用网关"
            return
        }
        // 百度直连没有 pathHost（身份在请求头），探测目标用百度示例域名，避免 `CONNECT :443` 非法握手。
        let ownTarget = policy.pathHost.isEmpty ? "www.baidu.com" : policy.pathHost
        probeHandshake(endpoint: endpoint, target: ownTarget) { [weak self] own in
            guard let self else { return }
            self.probeHandshake(endpoint: endpoint, target: "www.baidu.com") { foreign in
                self.gatewayProbeText = "白名单 \(own) · 真实目标 \(foreign)"
                ProxyLog.info("PROBE 网关 \(endpoint.name)：白名单 \(own) / 真实目标 \(foreign)")
            }
        }
    }

    private func probeHandshake(endpoint: GatewayEndpoint, target: String, done: @escaping (String) -> Void) {
        guard (1...65535).contains(endpoint.port),
              let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else {
            done("端口非法")
            return
        }
        let once = OnceFlag()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        let finish: (String) -> Void = { text in
            once.run {
                connection.cancel()
                done(text)
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { finish("超时") }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let request = GatewayHandshake.connectRequest(host: target, port: 443,
                                                              suffix: self.gatewayPolicy?.activeSuffix,
                                                              delHost: self.gatewayPolicy?.delHost ?? true,
                                                              identityHeaders: self.gatewayPolicy?.identityHeaders)
                connection.send(content: request, completion: .contentProcessed { error in
                    if error != nil {
                        finish("发送失败")
                        return
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, _ in
                        if let data, let status = GatewayHandshake.statusCode(in: data) {
                            finish(status == 200 ? "200" : "\(status)")
                        } else {
                            finish(isComplete ? "断开" : "非 HTTP")
                        }
                    }
                })
            case .failed:
                finish("连不上")
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue.global())
    }

    private func probeOutbound() {
        guard let url = URL(string: "https://www.baidu.com/") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8
        let started = Date()
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            guard let self else { return }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if let http = response as? HTTPURLResponse, error == nil {
                self.extProbeText = "ok \(http.statusCode) \(ms)ms"
                ProxyLog.info("SELFTEST 扩展出网：\(http.statusCode) \(ms)ms（扩展自己的连接没被吸进隧道）")
            } else {
                self.extProbeText = "fail " + (error?.localizedDescription ?? "无响应")
                ProxyLog.error("SELFTEST 扩展出网失败：\(self.extProbeText)")
                self.checkLeak(force: true)
            }
        }.resume()
    }


    /// 接管路由后隧道里会收到包：正常情况下只该有 UDP 之类的边角流量，
    /// HTTP(S) 的 TCP 连接应该全部被系统交给代理。这里专门盯着发往 80/443 的 SYN。
    private func startPacketCounter() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.packetCount += packets.count
            for packet in packets {
                if Self.isWebSyn(packet) { self.webSynCount += 1 }
                if Self.isUDP(packet) { self.udpPacketCount += 1 }
            }
            // 关键：以前这里只计数不处理，进隧道的包就被丢掉了。现在交给用户态栈转发。
            self.forwarder?.handle(packets)
            self.startPacketCounter()
        }
    }

    private func startLeakWatchdog() {
        watchdogTimer?.cancel()
        let started = Date()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.zaka.baidudirect.leakwatch"))
        timer.schedule(deadline: .now() + Self.leakCheckInterval, repeating: Self.leakCheckInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard Date().timeIntervalSince(started) >= Self.leakGraceSeconds else { return }
            self.checkLeak()
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func checkLeak(force: Bool = false) {
        guard routingEnabled, !autoReverted else { return }
        let connections = proxyServer?.connectionCountSnapshot ?? 0
        // 旧判据要求「代理 0 连接」，结果接管后 3 条连接进来了、32 个网页 SYN 还是落进隧道，
        // 判据永远不成立，手机就一直是「半通半死」。改成看比例：泄漏显著多于代理连接就认输。
        // v26：只有「代理一条连接都没收到」时才认输。原来的判据是「泄漏数 > max(2, 连接数×3)」，
        // 结果代理明明在工作（3 条连接），却被 32 个绕过代理的 SYN 判死——日志刚有起色就被掐掉。
        let leaked = webSynCount >= Self.leakSynThreshold
        let idle = connections == 0 && webSynCount >= 8
        guard force || (leaked && idle) else { return }

        autoReverted = true
        routingEnabled = false
        ProxyLog.error("AUTO_REVERT 隧道里出现 \(webSynCount) 个发往网页端口的 TCP SYN，代理却一条连接都没收到：系统没把流量交给代理。已回退为不接管路由，设备照常上网（代理不生效）")
        applySettings(proxyHost: proxyAddressInUse) { error in
            if let error {
                ProxyLog.error("回退设置下发失败：\(error.localizedDescription)")
            } else {
                ProxyLog.info("已回退：不再接管路由，代理仍是 \(self.proxyAddressInUse):\(TunnelConstants.listenPort)")
            }
        }
    }

    /// 判断一个 IPv4 包是不是「发往 80/443 的 TCP SYN」——那是本该被代理接走的连接。
    /// 隧道里的 UDP 包（协议号 17）：腾讯视频离线下载、QUIC、语音都在这类，
    /// 隧道没有用户态栈接住，只能被丢——这就是「网页能开、App 下载没网」的来源。
    static func isUDP(_ packet: Data) -> Bool {
        guard packet.count >= 20 else { return false }
        let bytes = [UInt8](packet.prefix(20))
        guard bytes[0] >> 4 == 4 else { return false }
        return bytes[9] == 17
    }

    static func isWebSyn(_ packet: Data) -> Bool {
        guard packet.count >= 20 else { return false }
        // v102u：取前 80 字节（最大 IP 头 60 + 最小 TCP 头 20）后先校验长度，
        // 旧代码只按 count>=40 取 40 字节就直接读 IHL 后的 TCP 字段，IP 带选项时会越界崩溃。
        let bytes = [UInt8](packet.prefix(80))
        guard bytes[0] >> 4 == 4, bytes[9] == 6 else { return false }
        let headerLength = Int(bytes[0] & 0x0F) * 4
        guard headerLength >= 20, bytes.count >= headerLength + 20 else { return false }
        let tcpOffset = headerLength
        let destinationPort = Int(bytes[tcpOffset + 2]) << 8 | Int(bytes[tcpOffset + 3])
        guard destinationPort == 443 || destinationPort == 80 else { return false }
        let flags = bytes[tcpOffset + 13]
        let syn = flags & 0x02 != 0
        let ack = flags & 0x10 != 0
        return syn && !ack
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
// MARK: - 用户态 TCP/IP 转发（v35）
//
// packet tunnel 只会读包/写包：不接管路由 → 系统代理不生效；接管路由 → 非代理流量被丢（无用户态栈）。
// 这里补上缺的那一层，最小可用实现：
//   TCP：扩展作为「对端」完成三次握手，载荷交给扩展自己的 socket 转发，回程数据重新封装成 TCP 段写回隧道；
//        带基本重传、乱序丢弃与空闲回收。
//   UDP：每个（目标 IP, 目标端口）一条 UDP socket，双向转发数据报（QUIC / 语音 / P2P 都在这类）。
// 扩展自己的出网不经过本隧道（已由「扩展出网」自检证实），所以不会再打成环。

enum USProto {
    static let tcp: UInt8 = 6
    static let udp: UInt8 = 17
}

enum USFlag {
    static let fin: UInt8 = 0x01
    static let syn: UInt8 = 0x02
    static let rst: UInt8 = 0x04
    static let psh: UInt8 = 0x08
    static let ack: UInt8 = 0x10
}

/// 一个 IPv4 包的解析结果。
struct USIPv4 {
    let src: [UInt8]
    let dst: [UInt8]
    let proto: UInt8
    let payload: [UInt8]
}

enum USIP {

    static func parse(_ data: Data) -> USIPv4? {
        let bytes = [UInt8](data)
        guard bytes.count >= 20, bytes[0] >> 4 == 4 else { return nil }
        let headerLength = Int(bytes[0] & 0x0F) * 4
        guard headerLength >= 20, bytes.count >= headerLength else { return nil }
        let totalLength = Int(bytes[2]) << 8 | Int(bytes[3])
        let end = min(bytes.count, totalLength == 0 ? bytes.count : totalLength)
        guard end >= headerLength else { return nil }
        let src = Array(bytes[12..<16])
        let dst = Array(bytes[16..<20])
        let proto = bytes[9]
        let payload = Array(bytes[headerLength..<end])
        return USIPv4(src: src, dst: dst, proto: proto, payload: payload)
    }

    static func build(src: [UInt8], dst: [UInt8], proto: UInt8, payload: [UInt8]) -> Data {
        var header: [UInt8] = [0x45, 0x00]
        let total = 20 + payload.count
        header.append(UInt8((total >> 8) & 0xFF))
        header.append(UInt8(total & 0xFF))
        header.append(contentsOf: [0x00, 0x00])          // identification
        header.append(contentsOf: [0x40, 0x00])          // don't fragment
        header.append(64)                                 // ttl
        header.append(proto)
        header.append(contentsOf: [0x00, 0x00])          // checksum 占位
        header.append(contentsOf: src)
        header.append(contentsOf: dst)
        var sum = checksum(header)
        header[10] = UInt8((sum >> 8) & 0xFF)
        header[11] = UInt8(sum & 0xFF)
        _ = sum
        return Data(header + payload)
    }

    /// 16 位反码和（用于 IP 头与 TCP/UDP 校验和）。
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return UInt16(~sum & 0xFFFF)
    }
}

struct USTCP {
    let srcPort: UInt16
    let dstPort: UInt16
    let seq: UInt32
    let ack: UInt32
    let flags: UInt8
    let window: UInt16
    let payload: [UInt8]

    static func parse(_ payload: [UInt8]) -> USTCP? {
        guard payload.count >= 20 else { return nil }
        let dataOffset = Int((payload[12] >> 4) & 0x0F) * 4
        guard dataOffset >= 20, payload.count >= dataOffset else { return nil }
        func be16(_ index: Int) -> UInt16 { UInt16(payload[index]) << 8 | UInt16(payload[index + 1]) }
        func be32(_ index: Int) -> UInt32 {
            (UInt32(payload[index]) << 24) | (UInt32(payload[index + 1]) << 16)
                | (UInt32(payload[index + 2]) << 8) | UInt32(payload[index + 3])
        }
        return USTCP(srcPort: be16(0),
                     dstPort: be16(2),
                     seq: be32(4),
                     ack: be32(8),
                     flags: payload[13],
                     window: be16(14),
                     payload: Array(payload[dataOffset...]))
    }

    /// 组一个 TCP 段（含校验和）。
    static func build(src: [UInt8], srcPort: UInt16, dst: [UInt8], dstPort: UInt16,
                      seq: UInt32, ack: UInt32, flags: UInt8,
                      window: UInt16 = 65535, payload: [UInt8] = []) -> [UInt8] {
        var header: [UInt8] = []
        header.append(UInt8((srcPort >> 8) & 0xFF)); header.append(UInt8(srcPort & 0xFF))
        header.append(UInt8((dstPort >> 8) & 0xFF)); header.append(UInt8(dstPort & 0xFF))
        header.append(UInt8((seq >> 24) & 0xFF)); header.append(UInt8((seq >> 16) & 0xFF))
        header.append(UInt8((seq >> 8) & 0xFF)); header.append(UInt8(seq & 0xFF))
        header.append(UInt8((ack >> 24) & 0xFF)); header.append(UInt8((ack >> 16) & 0xFF))
        header.append(UInt8((ack >> 8) & 0xFF)); header.append(UInt8(ack & 0xFF))
        header.append(0x50)                     // data offset 5，无选项
        header.append(flags)
        header.append(UInt8((window >> 8) & 0xFF)); header.append(UInt8(window & 0xFF))
        header.append(contentsOf: [0x00, 0x00])  // checksum 占位
        header.append(contentsOf: [0x00, 0x00])  // urgent pointer

        // 校验和要用伪首部：源 IP、目的 IP、0、协议号、TCP 长度
        var pseudo: [UInt8] = src + dst
        pseudo.append(0)
        pseudo.append(USProto.tcp)
        let tcpLength = header.count + payload.count
        pseudo.append(UInt8((tcpLength >> 8) & 0xFF))
        pseudo.append(UInt8(tcpLength & 0xFF))

        let sum = USIP.checksum(pseudo + header + payload)
        var segment = header
        segment[16] = UInt8((sum >> 8) & 0xFF)
        segment[17] = UInt8(sum & 0xFF)
        return segment + payload
    }
}

struct USUDP {
    let srcPort: UInt16
    let dstPort: UInt16
    let payload: [UInt8]

    static func parse(_ payload: [UInt8]) -> USUDP? {
        guard payload.count >= 8 else { return nil }
        func be16(_ index: Int) -> UInt16 { UInt16(payload[index]) << 8 | UInt16(payload[index + 1]) }
        let length = Int(be16(4))
        let end = length >= 8 ? min(payload.count, length) : payload.count
        return USUDP(srcPort: be16(0), dstPort: be16(2), payload: Array(payload[8..<end]))
    }

    static func build(src: [UInt8], srcPort: UInt16, dst: [UInt8], dstPort: UInt16, payload: [UInt8]) -> [UInt8] {
        let length = 8 + payload.count
        var header: [UInt8] = []
        header.append(UInt8((srcPort >> 8) & 0xFF)); header.append(UInt8(srcPort & 0xFF))
        header.append(UInt8((dstPort >> 8) & 0xFF)); header.append(UInt8(dstPort & 0xFF))
        header.append(UInt8((length >> 8) & 0xFF)); header.append(UInt8(length & 0xFF))
        header.append(contentsOf: [0x00, 0x00])   // 校验和置 0（IPv4 允许）
        return header + payload
    }
}

private func usDescription(_ ip: [UInt8]) -> String {
    ip.map(String.init).joined(separator: ".")
}

private func usRandomSequence() -> UInt32 {
    UInt32.random(in: 1_000_000...4_000_000_000)
}

/// 一条被接管的 TCP 连接：我们扮演对端，客户端是我们 LAN 侧的真实 App。
final class USTCPSession {
    let key: String
    let clientIP: [UInt8]
    let clientPort: UInt16
    let targetIP: [UInt8]
    let targetPort: UInt16

    var clientNext: UInt32            // 期望从客户端收到的下一个序号
    var ourNext: UInt32               // 我们下一个要发出去的序号
    let ourISN: UInt32

    var connection: NWConnection?
    var ready = false
    var ourFinSent = false
    var clientFinReceived = false
    var closed = false
    var startedAt = Date()
    var lastActive = Date()
    var pendingToUpstream: [Data] = []
    var unacked: [(seq: UInt32, bytes: [UInt8], at: Date, tries: Int)] = []

    var gatewayHost: String?
    /// 实际用上的网关名，导出 SESSION 行时用来标出口。
    var gatewayName = ""
    /// 是否尝试过网关：失败回退时 `gatewayHost` 会被清空，这一位单独记。
    var triedGateway = false
    /// 这条会话已经试过几个网关：走完一圈还不通才直连，避免一次失败就把整条连接计费。
    var gatewayAttempts = 0
    /// 上下行字节与「是否已落 SESSION」，关会话时写一行供导出按域名归账。
    var upBytes = 0
    var downBytes = 0
    var loggedSession = false
    /// v67：上游建连的硬边界与对冲。栈里最怕的不是慢，是「建连永远不返回」——
    /// 诊断里 QQ 空间视频那 13 条 443 会话 SYN 回应后再无数据、也不收尾，客户端一直转圈。
    var upstreamDeadline = Date.distantFuture
    var hedgeAt = Date.distantFuture
    var hedge: NWConnection?
    var hedgeConnected = false
    /// v68：当前是不是走直连、已经转过直连重试几次（最多 1 次，避免来回折腾）。
    var usingDirect = false
    var directAttempts = 0
    /// v68：这条会话是因为「高频重连目标」被改直连的（导出里单独标一行，计费归因才看得懂）。
    var hotDirect = false

    init(key: String, clientIP: [UInt8], clientPort: UInt16, targetIP: [UInt8], targetPort: UInt16, clientSequence: UInt32) {
        self.key = key
        self.clientIP = clientIP
        self.clientPort = clientPort
        self.targetIP = targetIP
        self.targetPort = targetPort
        self.clientNext = clientSequence &+ 1
        self.ourISN = usRandomSequence()
        self.ourNext = ourISN &+ 1
    }
}

/// 一条被接管的 UDP 流。
final class USUDPFlow {
    let key: String
    let clientIP: [UInt8]
    let clientPort: UInt16
    let targetIP: [UInt8]
    let targetPort: UInt16
    var connection: NWConnection?
    var ready = false
    var lastActive = Date()
    var pending: [[UInt8]] = []

    init(key: String, clientIP: [UInt8], clientPort: UInt16, targetIP: [UInt8], targetPort: UInt16) {
        self.key = key
        self.clientIP = clientIP
        self.clientPort = clientPort
        self.targetIP = targetIP
        self.targetPort = targetPort
    }
}


// MARK: DNS 反查（v37）

/// 隧道里能看到的 DNS 应答 → `IP → 域名` 反查表。
/// 有些连接的第一包拿不到 SNI（连接复用、明文、私有协议），这张表兜底。
enum USDNSMap {

    private static let lock = NSLock()
    private static var table: [String: (host: String, at: Date)] = [:]

    static func record(ip: String, host: String) {
        guard !ip.isEmpty, !host.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        table[ip] = (host.lowercased(), Date())
        if table.count > 4096 {
            let cut = Date().addingTimeInterval(-120)
            table = table.filter { $0.value.at > cut }
        }
    }

    static func host(for ip: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = table[ip], Date().timeIntervalSince(entry.at) < 300 else { return nil }
        return entry.host
    }

    /// v64：把 AAAA 查询的响应改写成「NOERROR + 0 条记录」。
    ///
    /// 日志里 34 条 `exit=未完成 up=0 down=0` 全是 IPv6 目标（`2408:871a:1901:15:2e:::443` 之类）：
    /// 隧道只做了 IPv4，App 拿到 AAAA 去连就是死路——QQ 空间的视频/图片 CDN 一走 IPv6 就卡住。
    /// 把这个响应抹成空答，App 会立刻退回 A 记录（IPv4）走隧道，不再空等。
    static func stripAAAA(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count >= 12 else { return nil }
        let qd = Int(bytes[4]) << 8 | Int(bytes[5])
        guard qd == 1 else { return nil }
        guard let (_, afterName) = readName(bytes, 12) else { return nil }
        var i = afterName
        guard i + 4 <= bytes.count else { return nil }
        let qtype = Int(bytes[i]) << 8 | Int(bytes[i + 1])
        guard qtype == 28 else { return nil }          // 28 = AAAA
        i += 4
        var out = Array(bytes[0..<2])                   // 原 ID
        out += [0x81, 0x80]                             // QR=1 RD=1 RA=1，RCODE=0
        out += [0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        out += Array(bytes[12..<i])                     // 原 question 段
        return out
    }

    static func parse(_ bytes: [UInt8]) {
        guard bytes.count >= 12 else { return }
        let qd = Int(bytes[4]) << 8 | Int(bytes[5])
        let an = Int(bytes[6]) << 8 | Int(bytes[7])
        guard an > 0, an < 64 else { return }
        var i = 12
        var q = 0
        while q < qd {
            guard let (_, next) = readName(bytes, i) else { return }
            i = next + 4
            q += 1
        }
        var n = 0
        while n < an {
            guard let (name, afterName) = readName(bytes, i) else { return }
            i = afterName
            guard i + 10 <= bytes.count else { return }
            let type = Int(bytes[i]) << 8 | Int(bytes[i + 1])
            let rdlen = Int(bytes[i + 8]) << 8 | Int(bytes[i + 9])
            i += 10
            guard rdlen > 0, i + rdlen <= bytes.count else { return }
            if type == 1, rdlen == 4 {
                record(ip: "\(bytes[i]).\(bytes[i + 1]).\(bytes[i + 2]).\(bytes[i + 3])", host: name)
            }
            i += rdlen
            n += 1
        }
    }

    private static func readName(_ b: [UInt8], _ start: Int) -> (String, Int)? {
        var labels: [String] = []
        var i = start
        var nextReturn = start
        var jumped = false
        var hops = 0
        while i < b.count, hops < 24 {
            let len = Int(b[i])
            if len == 0 {
                if !jumped { nextReturn = i + 1 }
                break
            }
            if len & 0xC0 == 0xC0 {
                guard i + 1 < b.count else { return nil }
                let ptr = (len & 0x3F) << 8 | Int(b[i + 1])
                if !jumped { nextReturn = i + 2 }
                jumped = true
                i = ptr
                hops += 1
                continue
            }
            guard i + 1 + len <= b.count else { return nil }
            labels.append(String(decoding: b[(i + 1)..<(i + 1 + len)], as: UTF8.self))
            i += 1 + len
            hops += 1
        }
        guard !labels.isEmpty else { return nil }
        return (labels.joined(separator: "."), nextReturn)
    }
}

/// 用户态转发器：解包 → 交给 socket → 回包写回隧道。
/// v37 起 TCP 也走网关：先从首包嗅探域名，再发裸 CONNECT（网关只认域名 + 禁 Host/UA）。
final class USForwarder {

    private let queue = DispatchQueue(label: "com.zaka.baidudirect.usstack")
    private let write: ([Data]) -> Void
    private let gateway: GatewayPolicy?
    /// v88：当前方案，决定用户态栈读哪一份直连名单（云盘/反诈/百度）。
    private let allowlistKind: ProxyProfileKind
    private var gatewayCursor = 0
    /// 单个网关连不上后的冷却（按网关 IP 记 30 秒）。不再「连续失败就整条链路停 60 秒」——
    /// 那会把本来能免流的网页一起推去直连。
    private var gwSkipUntil: [String: Date] = [:]
    private var tcpSessions: [String: USTCPSession] = [:]
    private var udpFlows: [String: USUDPFlow] = [:]
    private var timer: DispatchSourceTimer?

    // v66：1300 比 1400 更不容易碰隧道 MTU 边界（1500 - 20 IP - 20 TCP = 1460，留够余量），
    // 重传 0.6→0.35 秒、计时器 0.25→0.08 秒——日志里用户态栈的大流量连接只有 7–50KB/s，
    // 而同一时刻代理路径能跑 1MB/s+，差别就在漏一段就干等 0.6 秒。
    private static let maxSegment = 1300
    /// v87：180 → 65 秒。原来 3 分钟才断，日志里 stack 侧仍有 18 条 ≥30 秒的空闲会话占着槽位。
    private static let tcpIdle: TimeInterval = 65
    /// v102：60 → 30 秒。通话结束或中继切换后，旧 UDP socket 早点回收，
    /// 少留一批「还挂着但已经没人用」的连接，也少占文件描述符。
    private static let udpIdle: TimeInterval = 30
    /// v102：单条 UDP 流在 ready 之前最多攒 64 个包（原来无上限）。
    private static let udpPendingLimit = 64
    /// v102：UDP 流总数上限。微信语音会在一轮通话里换十几个中继地址，
    /// 加上其它 App 的 UDP，流表能涨到几百条；超限先回收最久没活动的。
    private static let udpFlowLimit = 256
    private static let retransmitAfter: TimeInterval = 0.35
    private static let maxRetries = 6
    /// v68：上游（网关 CONNECT 或直连）从发起到 ready 的上限。**不再一到点就 RST**：
    /// v67 是 5 秒直接回 RST，QQ 的登录/消息长连接被这样打断，App 侧就判定「无网络」。
    /// 现在改成「网关这条不通就先转直连再等一个窗口，两条都不通才放弃」。
    private static let upstreamTimeout: TimeInterval = 10
    /// v68：网关慢到这个点还没 200，就同时起一条直连对冲，谁先通谁上场。
    /// 2.5 秒是故意的：太早对冲会让同一目标多出一倍连接（v67 的 1.2 秒在 QQ 那种高频重连下会翻倍）。
    private static let hedgeDelay: TimeInterval = 2.5

    private(set) var tcpOpened = 0
    private(set) var udpForwarded = 0
    private(set) var dropped = 0
    /// v67：被主动丢掉的 QUIC（UDP 443）包数。
    private(set) var quicDropped = 0
    /// v102：ready 前积压超限被丢掉的 UDP 包数（语音抖动时会涨，用于判断是不是这里丢的）。
    private(set) var udpPendingDropped = 0
    /// QUIC 丢弃开关的本地缓存，2 秒刷新一次，避免每个包都读 UserDefaults。
    private var dropQUIC = false
    /// v102v：初始应为 distantPast（缓存过期），写 distantFuture 会让 `now >= dropQUICReadAt` 恒为 false，
    /// 这个开关永远读不到（与 ConfigStore.cachedContainerAt 同一类反向缓存 bug）。
    private var dropQUICReadAt = Date.distantPast
    /// v68：同一目标 10 秒内重复的「接管」行不再写盘 —— 腾讯遥测 `…:8081` 一分钟能刷 71 行，
    /// 把真正有用的网关/SESSION 行挤出了「最近 300 条」窗口。
    private var takeoverLoggedAt: [String: Date] = [:]
    /// v68：高频重连目标临时直连。诊断（20261201-150655）里 QQ 空间对 `157.148.61.240:80`
    /// 两分钟开了 200 条连接、每条都要多付一次 200–500ms 的网关握手 —— 这类轮询/心跳目标
    /// 免流收益只有几 KB，但延迟会叠成「QQ 无网络」。同一目标 60 秒内第 10 条起改直连，5 分钟后复位。
    private var hotTargets: [String: (hits: Int, since: Date, until: Date)] = [:]
    /// v69：判定错的「热目标」晾多久。诊断 20261201-174148 里 `free-c1-ykx…:443` 单条 1.2MB 的
    /// 视频流被当成轮询改直连，3MB 计费——所以只要看到单条超过 8KB 就地取消并晾 10 分钟。
    private var hotBlocked: [String: Date] = [:]
    /// v79：直连名单命中的日志节流（同一域名 60 秒只记一行，别把 3000 行日志挤爆）。
    private var allowlistLoggedAt: [String: Date] = [:]
    /// v81：GATEWAY403 去重。
    private var gateway403Noted = Set<String>()

    /// v81：同一目标只记一次 403 标记。
    private func noteGateway403(_ host: String) -> Bool {
        guard !gateway403Noted.contains(host) else { return false }
        if gateway403Noted.count > 512 { gateway403Noted.removeAll() }
        gateway403Noted.insert(host)
        return true
    }
    private(set) var gwTcp = 0
    private(set) var gwTcpFail = 0
    private(set) var directTcp = 0
    /// 嗅探不到域名、按目标 IP 走网关的条数（v44）。
    private(set) var ipTunnel = 0

    /// v102u：诊断读取的线程安全快照（这些计数在 USForwarder 串行队列里读写）。
    struct Stats {
        let tcpOpened: Int
        let udpForwarded: Int
        let dropped: Int
        let quicDropped: Int
        let udpPendingDropped: Int
        let gwTcp: Int
        let gwTcpFail: Int
        let directTcp: Int
        let ipTunnel: Int
    }

    var stats: Stats {
        queue.sync {
            Stats(tcpOpened: tcpOpened, udpForwarded: udpForwarded, dropped: dropped,
                  quicDropped: quicDropped, udpPendingDropped: udpPendingDropped,
                  gwTcp: gwTcp, gwTcpFail: gwTcpFail, directTcp: directTcp, ipTunnel: ipTunnel)
        }
    }

    init(gateway: GatewayPolicy?, allowlistKind: ProxyProfileKind = .pan,
         write: @escaping ([Data]) -> Void) {
        self.gateway = gateway
        self.allowlistKind = allowlistKind
        self.write = write
    }

    func start() {
        queue.async {
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.08, repeating: 0.08)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            for session in self.tcpSessions.values {
                session.closed = true
                session.hedge?.cancel()
                session.connection?.cancel()
            }
            for flow in self.udpFlows.values { flow.connection?.cancel() }
            self.tcpSessions.removeAll()
            self.udpFlows.removeAll()
        }
    }

    func handle(_ packets: [Data]) {
        queue.async {
            for packet in packets { self.handleOne(packet) }
        }
    }

    private func handleOne(_ packet: Data) {
        guard let ip = USIP.parse(packet) else { dropped += 1; return }
        switch ip.proto {
        case USProto.tcp:
            handleTCP(ip)
        case USProto.udp:
            handleUDP(ip)
        default:
            dropped += 1
        }
    }

    // MARK: TCP

    private func handleTCP(_ ip: USIPv4) {
        guard let tcp = USTCP.parse(ip.payload) else { dropped += 1; return }
        let key = "\(usDescription(ip.src)):\(tcp.srcPort)>\(usDescription(ip.dst)):\(tcp.dstPort)"

        if tcp.flags & USFlag.rst != 0 {
            if let session = tcpSessions[key] {
                teardown(session)
            }
            return
        }

        if tcp.flags & USFlag.syn != 0 && tcp.flags & USFlag.ack == 0 {
            if let existing = tcpSessions[key] {
                // 客户端在重传 SYN：把 SYN-ACK 再发一次
                emitTCP(session: existing, flags: USFlag.syn | USFlag.ack,
                        seq: existing.ourISN, ack: existing.clientNext, payload: [])
                return
            }
            let session = USTCPSession(key: key,
                                       clientIP: ip.src,
                                       clientPort: tcp.srcPort,
                                       targetIP: ip.dst,
                                       targetPort: tcp.dstPort,
                                       clientSequence: tcp.seq)
            tcpSessions[key] = session
            tcpOpened += 1
            let targetKey = "\(usDescription(ip.dst)):\(tcp.dstPort)"
            if Date().timeIntervalSince(takeoverLoggedAt[targetKey] ?? .distantPast) >= 10 {
                if takeoverLoggedAt.count > 512 { takeoverLoggedAt.removeAll() }
                takeoverLoggedAt[targetKey] = Date()
                ProxyLog.info("US TCP \(key) 接管：SYN 已回应，开始连目标")
            }
            emitTCP(session: session, flags: USFlag.syn | USFlag.ack,
                    seq: session.ourISN, ack: session.clientNext, payload: [])
            beginUpstream(session)
            return
        }

        guard let session = tcpSessions[key] else {
            // 不认识的段：回 RST，免得客户端一直重传
            emitTCPSegment(src: ip.dst, srcPort: tcp.dstPort, dst: ip.src, dstPort: tcp.srcPort,
                           seq: tcp.ack, ack: tcp.seq &+ UInt32(tcp.payload.count), flags: USFlag.rst | USFlag.ack)
            dropped += 1
            return
        }

        session.lastActive = Date()

        // 处理客户端对我们数据的确认
        if tcp.flags & USFlag.ack != 0 {
            session.unacked.removeAll { entry in
                let end = entry.seq &+ UInt32(entry.bytes.count)
                return Int32(bitPattern: tcp.ack &- end) >= 0
            }
        }

        if !tcp.payload.isEmpty {
            let end = tcp.seq &+ UInt32(tcp.payload.count)
            if tcp.seq == session.clientNext {
                session.clientNext = end
                if session.ready, let connection = session.connection {
                    session.upBytes += tcp.payload.count
                    TrafficMeter.shared.add(tcp.payload.count, gateway: session.gatewayHost != nil, lane: .stack)
                    connection.send(content: Data(tcp.payload), completion: .contentProcessed { _ in })
                } else {
                    session.pendingToUpstream.append(Data(tcp.payload))
                }
            } else if Int32(bitPattern: tcp.seq &- session.clientNext) < 0 {
                // 重复段：只补一个 ACK，不重复转发
            } else {
                // 乱序：丢弃，让客户端重传
            }
            emitTCP(session: session, flags: USFlag.ack, seq: session.ourNext, ack: session.clientNext, payload: [])
        }

        if tcp.flags & USFlag.fin != 0 {
            session.clientFinReceived = true
            session.clientNext = session.clientNext &+ 1
            emitTCP(session: session, flags: USFlag.ack, seq: session.ourNext, ack: session.clientNext, payload: [])
            if !session.ourFinSent {
                session.ourFinSent = true
                emitTCP(session: session, flags: USFlag.fin | USFlag.ack, seq: session.ourNext, ack: session.clientNext, payload: [])
                session.ourNext = session.ourNext &+ 1
            }
            session.connection?.cancel()
            teardown(session)
        }
    }

    // MARK: 向上游建连（v37：有域名走域名、没有就按 IP，都是裸 CONNECT 进网关）

    private func beginUpstream(_ session: USTCPSession) {
        guard !session.closed, session.connection == nil else { return }
        // v60：8000–8999 的明文 HTTP 也先试网关（实测 CONNECT 该端口回 200），拿不到域名就按 IP 走网关，
        // 网关全失败照旧回退直连，不会把连接卡死。
        // v63（方案一）：端口条件放开到「除强制直连端口外全部」，非常规端口（CDN 的 58001/4430 等）
        // 也先试网关。风险控制：失败过的目标 IP:端口进 GatewaySkipCache，到期前同目标直接直连。
        let targetPort = session.targetPort
        // v68：高频重连目标直接直连（见 hotTargets 注释），避免把轮询拖成超时。
        if isHotTarget("\(usDescription(session.targetIP)):\(targetPort)") {
            session.hotDirect = true
            directTcp += 1
            connectDirect(session)
            return
        }
        // v79：直连名单命中就直接直连。用户态栈只能靠 DNS 反查到的域名来判断，
        // 反查不到域名时按 IP 走，名单管不到（与代理路径的后缀匹配口径一致）。
        let knownHost = USDNSMap.host(for: usDescription(session.targetIP))
        if let knownHost, DirectAllowlist.matches(knownHost, for: allowlistKind) {
            noteAllowlistHit(knownHost)
            directTcp += 1
            connectDirect(session)
            return
        }
        let gatewayPort = GatewayPortPolicy.allowsGateway(Int(targetPort))
            && !GatewaySkipCache.shared.isSkipped(host: usDescription(session.targetIP), port: Int(targetPort))
        if gateway != nil, gatewayPort {
            // v67：**不再等首包嗅 SNI**。那一步最多白等 4 秒，而客户端 TLS 握手只忍 2–3 秒，
            // 结果就是「SYN 已回应」之后既没数据、也不收尾 —— 诊断（20261201-143334）里
            // QQ 空间视频那 13 条发往 121.29.2.x:443 的会话就是这个死法。
            // 网关实测接受裸 IP 的 CONNECT（`CONNECT 121.29.2.30:443@hydownload.pan.wo.cn` → 200），
            // 所以直接按 DNS 反查到的域名、拿不到就拿目标 IP 建连；SNI 只留给重试时改名用。
            if knownHost == nil { ipTunnel += 1 }
            connectViaGateway(session, host: knownHost ?? usDescription(session.targetIP))
            return
        }
        directTcp += 1
        connectDirect(session)
    }

    /// 同一目标 60 秒内第 10 条连接起判定为「高频轮询」，5 分钟内改直连。
    private func isHotTarget(_ key: String) -> Bool {
        let now = Date()
        if let until = hotBlocked[key] {
            if now < until { return false }
            hotBlocked[key] = nil
        }
        if let item = hotTargets[key], now < item.until, item.hits >= 20 { return true }
        var hits = 1
        var since = now
        if let item = hotTargets[key], now.timeIntervalSince(item.since) < 60, now < item.until {
            hits = item.hits + 1
            since = item.since
        }
        // v81：门槛 10 → 20（60 秒内）。日志里 157.148.62.201 这类目标既有免流也有直连，
        // 10 条就判「高频轮询」会把本该走网关的流量推去计费；20 条才更接近真轮询。
        if hits >= 20 {
            if hotTargets.count > 256 { hotTargets.removeAll() }
            hotTargets[key] = (hits: hits, since: since, until: now.addingTimeInterval(300))
            ProxyLog.info("USHOT \(key) 60 秒内第 \(hits) 条，改直连 5 分钟（轮询/心跳类，网关延迟会叠成超时）")
        } else {
            hotTargets[key] = (hits: hits, since: since, until: .distantFuture)
        }
        return false
    }

    private func shouldDropQUIC() -> Bool {
        let now = Date()
        if now >= dropQUICReadAt {
            dropQUICReadAt = now.addingTimeInterval(2)
            dropQUIC = UserDefaults(suiteName: AppGroup.identifier)?.bool(forKey: "us.dropQUIC") ?? false
        }
        return dropQUIC
    }

    /// v79：名单命中记一行日志（节流），方便事后在诊断里对账。
    private func noteAllowlistHit(_ host: String) {
        let now = Date()
        if let last = allowlistLoggedAt[host], now.timeIntervalSince(last) < 60 { return }
        allowlistLoggedAt[host] = now
        ProxyLog.info("直连名单命中：\(host)（按名单直连，不试网关）")
    }

    private func isGatewaySkipped(_ host: String) -> Bool {
        guard let until = gwSkipUntil[host] else { return false }
        if Date() < until { return true }
        gwSkipUntil[host] = nil
        return false
    }

    private func noteGatewayResult(_ ok: Bool, name: String, target: String, detail: String) {
        if ok {
            gwTcp += 1
            ProxyLog.info("USGATEWAY 成功 \(name) → CONNECT \(target)")
        } else {
            gwTcpFail += 1
            ProxyLog.info("USGATEWAY 失败 \(name) → \(detail)")
        }
    }

    private func connectViaGateway(_ session: USTCPSession, host: String) {
        guard let gateway, !gateway.servers.isEmpty else {
            directTcp += 1
            connectDirect(session)
            return
        }
        let ordered = gateway.orderedServers
        let available = ordered.filter { !isGatewaySkipped($0.host) }
        let pool = available.isEmpty ? ordered : available
        let endpoint = pool[gatewayCursor % pool.count]
        gatewayCursor += 1
        // v102u：网关端口按条目配置（原来写死 443，App 里改过端口的网关在用户态栈不生效）。
        guard (1...65535).contains(endpoint.port),
              let gwPort = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else {
            directTcp += 1
            connectDirect(session)
            return
        }
        session.gatewayHost = host
        // 出口名要写进 SESSION（`网关_云盘官方`），v44 只声明没赋值，日志里一直显示成 `网关_`。
        session.gatewayName = endpoint.name
        session.triedGateway = true
        // v67：网关握手硬超时 + 对冲时间点（tick 里用）。握手正常 60–300ms，2.5 秒还没 200 就同时起直连。
        session.upstreamDeadline = Date().addingTimeInterval(Self.upstreamTimeout)
        session.hedgeAt = Date().addingTimeInterval(Self.hedgeDelay)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: gwPort, using: parameters)
        session.connection = connection
        connection.stateUpdateHandler = { [weak self, weak session] state in
            guard let self, let session else { return }
            self.queue.async {
                switch state {
                case .ready:
                    // v102u：握手统一走 GatewayHandshake —— 百度直连靠固定请求头（Host/X-T5-Auth），
                    // 旧代码一律拼 `@后缀`，pathHost 为空的百度方案会发 `CONNECT host:port@` 必被拒。
                    let request = GatewayHandshake.connectRequest(host: host,
                                                                  port: Int(session.targetPort),
                                                                  suffix: gateway.activeSuffix,
                                                                  delHost: gateway.delHost,
                                                                  identityHeaders: gateway.identityHeaders)
                    connection.send(content: request, completion: .contentProcessed { _ in })
                    self.readGatewayReply(session, connection: connection, endpointName: endpoint.name, host: host)
                case .failed, .cancelled:
                    guard !session.closed, session.connection === connection else { return }
                    self.noteGatewayResult(false, name: endpoint.name, target: host, detail: "连不上网关")
                    // 只把这个网关晾 8 秒（v52 从 30 秒收紧），换下一个；不再整条链路回退直连。
                    self.gwSkipUntil[endpoint.host] = Date().addingTimeInterval(8)
                    self.gatewayRetryOrDirect(session, host: host)
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func readGatewayReply(_ session: USTCPSession, connection: NWConnection, endpointName: String, host: String) {
        var buffer = Data()
        func readHead() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak session] data, _, isComplete, error in
                guard let self, let session else { return }
                self.queue.async {
                    guard !session.closed, session.connection === connection else { return }
                    if let data, !data.isEmpty { buffer.append(data) }
                    if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                        let head = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                        let first = head.split(separator: "\r\n").first.map(String.init) ?? ""
                        if first.contains(" 200") {
                            session.ready = true
                            session.upstreamDeadline = .distantFuture
                            session.hedgeAt = .distantFuture
                            session.hedge?.cancel()
                            session.hedge = nil
                            self.noteGatewayResult(true, name: endpointName, target: "\(host):\(session.targetPort)", detail: first)
                            for chunk in session.pendingToUpstream {
                                session.upBytes += chunk.count
                                TrafficMeter.shared.add(chunk.count, gateway: true, lane: .stack)
                                connection.send(content: chunk, completion: .contentProcessed { _ in })
                            }
                            session.pendingToUpstream.removeAll()
                            let rest = buffer[range.upperBound...]
                            if !rest.isEmpty { self.sendToClient(session, payload: [UInt8](rest)) }
                            self.pumpUpstream(session)
                            return
                        }
                        // v81：网关 403（目标不在免流白名单内）也记一笔固定格式，供 App 侧自动补名单。
                        if first.contains(" 403"), self.noteGateway403(host) {
                            ProxyLog.info("GATEWAY403 host=\(host) port=\(session.targetPort)")
                        }
                        // v64：503 是 squid 连不上目标（P2P 端口常见，实测同一目标 200/503 交替），
                        // 记进跳过表，10 分钟内同目标 IP:端口 直接直连，别每条都串一遍。
                        if first.contains(" 503"), !GatewayPortPolicy.isWeb(Int(session.targetPort)) {
                            GatewaySkipCache.shared.skip(host: usDescription(session.targetIP),
                                                         port: Int(session.targetPort),
                                                         seconds: 120)
                        }
                        // 非 200：这条网关不通，回退直连（目标数据还没开始，安全）
                        // v52：这一次失败不再直接判死。先换下一个网关，整圈走完才直连——
                        // 诊断里那条 1.3MB 的 csyrtcs 视频，就是一次握手失败被打成计费的。
                        self.noteGatewayResult(false, name: endpointName, target: host, detail: first)
                        connection.cancel()
                        self.gatewayRetryOrDirect(session, host: host)
                        return
                    }
                    if isComplete || error != nil || buffer.count > 8192 {
                        self.noteGatewayResult(false, name: endpointName, target: host, detail: error?.localizedDescription ?? "应答断开")
                        connection.cancel()
                        self.gatewayRetryOrDirect(session, host: host)
                        return
                    }
                    readHead()
                }
            }
        }
        readHead()
    }

    /// 网关这条不通时：换下一个网关，最多再试 2 个（共 3 次），全不通才直连。
    /// v62：原来要把 5–6 个网关走完一圈，每圈单次超时上限又长，长连接被拖死；3 次足够判定。
    private func gatewayRetryOrDirect(_ session: USTCPSession, host: String) {
        // v64：非常规端口只试 1 个网关。实测这类端口要么直接 200，要么 503/超时，
        // 轮换 3 个网关只会把首次建连拖到 9 秒（视频分片等不起）；失败后靠跳过缓存直连。
        let total = GatewayPortPolicy.isWeb(Int(session.targetPort))
            ? min(3, max(1, gateway?.orderedServers.count ?? 1))
            : 1
        session.gatewayAttempts += 1
        session.connection = nil
        if session.gatewayAttempts < total {
            ProxyLog.info("USGATEWAY 换下一个（第 \(session.gatewayAttempts) 次）：\(host)")
            connectViaGateway(session, host: host)
            return
        }
        // v63：这个目标给网关就是不通（非常规端口的典型结局），记进全局跳过表，
        // 5 分钟内这条目标 IP:端口 再来就直接直连，不再每条都赔 3 个网关 × 3 秒。
        if !GatewayPortPolicy.isWeb(Int(session.targetPort)) {
            GatewaySkipCache.shared.skip(host: usDescription(session.targetIP),
                                         port: Int(session.targetPort),
                                         seconds: 90)
        }
        directTcp += 1
        connectDirect(session)
    }

    /// v68：直连用的一组参数（集中一处，别的地方别再手搓）。
    /// 原本想把直连钉成 IPv4（日志里 `api.ipify.org:443`、`2402:…` 都是 AAAA 先试 4 秒超时），
    /// 但 `NWProtocolIP.Options` 在这套 SDK 里没有可用的公开初始化器（CI 报 no accessible initializers），
    /// 所以退回普通 TCP 参数；IPv6 那条改成「IPv6 字面量目标超时收到 2 秒」来止损。
    private func directParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    private func connectDirect(_ session: USTCPSession) {
        guard !session.closed, session.connection == nil else { return }
        // 走到这里就是直连（含网关失败回退），必须把域名字段清掉，否则流量会被误记成免流。
        session.gatewayHost = nil
        session.usingDirect = true
        session.upstreamDeadline = Date().addingTimeInterval(Self.upstreamTimeout)
        session.hedgeAt = .distantFuture
        guard let port = NWEndpoint.Port(rawValue: session.targetPort) else {
            resetSession(session)
            return
        }
        let parameters = directParameters()
        let connection = NWConnection(host: NWEndpoint.Host(usDescription(session.targetIP)),
                                      port: port,
                                      using: parameters)
        session.connection = connection
        connection.stateUpdateHandler = { [weak self, weak session] state in
            guard let self, let session else { return }
            self.queue.async {
                switch state {
                case .ready:
                    session.ready = true
                    session.upstreamDeadline = .distantFuture
                    for chunk in session.pendingToUpstream {
                        // v102u：直连就绪前积压的上行字节也要计入本会话/计量（网关与对冲路径已计，只有这里漏了）。
                        session.upBytes += chunk.count
                        TrafficMeter.shared.add(chunk.count, gateway: false, lane: .stack)
                        connection.send(content: chunk, completion: .contentProcessed { _ in })
                    }
                    session.pendingToUpstream.removeAll()
                    self.pumpUpstream(session)
                case .failed, .cancelled:
                    if !session.closed { self.resetSession(session) }
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    /// v67：网关握手慢的时候同时起一条直连。日志里发往 121.29.2.x:443 这类联通 CDN 的 CONNECT，
    /// 网关要 5 秒才回 200，而客户端 2–3 秒就放弃并重连 —— 死循环就是「一直加载中」。
    /// 谁先通谁上场：直连先通就接管会话、取消网关那条；网关先通就取消这条，免流不受影响。
    private func startHedgeDirect(_ session: USTCPSession) {
        guard !session.closed, !session.ready,
              let port = NWEndpoint.Port(rawValue: session.targetPort) else { return }
        let parameters = directParameters()
        let connection = NWConnection(host: NWEndpoint.Host(usDescription(session.targetIP)),
                                      port: port, using: parameters)
        session.hedge = connection
        connection.stateUpdateHandler = { [weak self, weak session] state in
            guard let self, let session else { return }
            self.queue.async {
                guard !session.closed else {
                    connection.cancel()
                    if session.hedge === connection { session.hedge = nil }
                    return
                }
                switch state {
                case .ready:
                    guard !session.ready, session.hedge === connection else {
                        connection.cancel()
                        if session.hedge === connection { session.hedge = nil }
                        return
                    }
                    session.hedge = nil
                    session.connection?.cancel()
                    session.connection = connection
                    session.gatewayHost = nil
                    session.hedgeConnected = true
                    session.ready = true
                    session.upstreamDeadline = .distantFuture
                    ProxyLog.info("USUP 网关太慢，改直连 \(usDescription(session.targetIP)):\(session.targetPort)")
                    for chunk in session.pendingToUpstream {
                        session.upBytes += chunk.count
                        TrafficMeter.shared.add(chunk.count, gateway: false, lane: .stack)
                        connection.send(content: chunk, completion: .contentProcessed { _ in })
                    }
                    session.pendingToUpstream.removeAll()
                    self.pumpUpstream(session)
                case .failed, .cancelled:
                    if session.hedge === connection { session.hedge = nil }
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func pumpUpstream(_ session: USTCPSession) {
        guard let connection = session.connection, session.ready, !session.closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self, weak session] data, _, isComplete, error in
            guard let self, let session else { return }
            self.queue.async {
                if let data, !data.isEmpty {
                    session.lastActive = Date()
                    self.sendToClient(session, payload: [UInt8](data))
                }
                if isComplete || error != nil {
                    self.sendFinToClient(session)
                    return
                }
                self.pumpUpstream(session)
            }
        }
    }

    private func sendToClient(_ session: USTCPSession, payload: [UInt8]) {
        session.downBytes += payload.count
        TrafficMeter.shared.add(payload.count, gateway: session.gatewayHost != nil, lane: .stack)
        var offset = 0
        var segments: [Data] = []
        while offset < payload.count {
            let end = min(offset + Self.maxSegment, payload.count)
            let chunk = Array(payload[offset..<end])
            let seq = session.ourNext
            session.ourNext = session.ourNext &+ UInt32(chunk.count)
            let segment = makeTCPSegment(session: session, flags: USFlag.ack | USFlag.psh,
                                         seq: seq, ack: session.clientNext, payload: chunk)
            session.unacked.append((seq: seq, bytes: chunk, at: Date(), tries: 0))
            segments.append(segment)
            offset = end
        }
        // v66：一次 writePackets 提交整批段，不再每段一次系统调用（大流量下省掉大量开销）。
        if !segments.isEmpty { write(segments) }
    }

    private func sendFinToClient(_ session: USTCPSession) {
        guard !session.ourFinSent, !session.closed else { return }
        session.ourFinSent = true
        emitTCP(session: session, flags: USFlag.fin | USFlag.ack, seq: session.ourNext, ack: session.clientNext, payload: [])
        session.ourNext = session.ourNext &+ 1
    }

    private func emitTCP(session: USTCPSession, flags: UInt8, seq: UInt32, ack: UInt32, payload: [UInt8]) {
        write([makeTCPSegment(session: session, flags: flags, seq: seq, ack: ack, payload: payload)])
    }

    private func makeTCPSegment(session: USTCPSession, flags: UInt8, seq: UInt32, ack: UInt32, payload: [UInt8]) -> Data {
        let tcpBytes = USTCP.build(src: session.targetIP, srcPort: session.targetPort,
                                   dst: session.clientIP, dstPort: session.clientPort,
                                   seq: seq, ack: ack, flags: flags, payload: payload)
        return USIP.build(src: session.targetIP, dst: session.clientIP, proto: USProto.tcp, payload: tcpBytes)
    }

    private func emitTCPSegment(src: [UInt8], srcPort: UInt16, dst: [UInt8], dstPort: UInt16,
                                seq: UInt32, ack: UInt32, flags: UInt8) {
        let tcpBytes = USTCP.build(src: src, srcPort: srcPort, dst: dst, dstPort: dstPort,
                                   seq: seq, ack: ack, flags: flags, payload: [])
        write([USIP.build(src: src, dst: dst, proto: USProto.tcp, payload: tcpBytes)])
    }

    private func resetSession(_ session: USTCPSession) {
        guard !session.closed else { return }
        session.closed = true
        logSession(session)
        session.hedge?.cancel()
        session.hedge = nil
        emitTCP(session: session, flags: USFlag.rst | USFlag.ack, seq: session.ourNext, ack: session.clientNext, payload: [])
        session.connection?.cancel()
        tcpSessions.removeValue(forKey: session.key)
    }

    private func teardown(_ session: USTCPSession) {
        session.closed = true
        logSession(session)
        session.hedge?.cancel()
        session.hedge = nil
        session.connection?.cancel()
        tcpSessions.removeValue(forKey: session.key)
    }

    /// 关会话时落一行 SESSION：域名（嗅探到的或 DNS 反查）、出口、上下行字节、耗时。
    /// 用户态栈里多数是 App 的私有 TCP，这一行决定它在导出报告里算「免流」还是「计费」。
    private func logSession(_ session: USTCPSession) {
        guard !session.loggedSession else { return }
        session.loggedSession = true
        // v69：大流量目标不该被判成「高频轮询」。一旦发现这条热目标其实在搬大文件，
        // 立刻解除并晾 10 分钟，让后面的连接回到网关（免流）。
        if session.hotDirect, session.upBytes + session.downBytes > 8192 {
            let key = "\(usDescription(session.targetIP)):\(session.targetPort)"
            hotBlocked[key] = Date().addingTimeInterval(600)
            hotTargets.removeValue(forKey: key)
            ProxyLog.info("USHOT 取消 \(key)（单条 \(session.upBytes + session.downBytes) 字节，是大流量不是轮询，回网关）")
        }
        guard session.upBytes + session.downBytes > 0 else { return }
        let ip = usDescription(session.targetIP)
        let host = session.gatewayHost ?? USDNSMap.host(for: ip) ?? ip
        let exit: String
        if session.gatewayHost != nil, session.ready {
            exit = "网关_\(session.gatewayName)"
        } else if session.hotDirect {
            exit = "直连:高频重连"
        } else if session.hedgeConnected {
            exit = "直连:网关太慢"
        } else if session.triedGateway {
            exit = "直连:网关回退"
        } else {
            exit = "直连:无域名或非网页端口"
        }
        let ms = Int(Date().timeIntervalSince(session.startedAt) * 1000)
        ProxyLog.info("SESSION host=\(host) port=\(session.targetPort) exit=\(exit) up=\(session.upBytes) down=\(session.downBytes) ms=\(ms) lane=stack")
    }

    // MARK: UDP

    private func handleUDP(_ ip: USIPv4) {
        guard let udp = USUDP.parse(ip.payload) else { dropped += 1; return }
        // v67：「隧道内丢弃 QUIC（UDP 443）」开关。QUIC 在隧道里只能直连转发，免不了流、还常卡；
        // 丢掉之后 App 会退回 TCP，走网关就免流。开关读 App Group，2 秒刷新一次，拨动后不用重开隧道。
        if udp.dstPort == 443, shouldDropQUIC() {
            dropped += 1
            quicDropped += 1
            if quicDropped % 50 == 1 {
                ProxyLog.info("US QUIC 丢弃 \(usDescription(ip.dst)):443（累计 \(quicDropped) 个，逼 App 退回 TCP 走网关）")
            }
            return
        }
        let key = "\(usDescription(ip.src)):\(udp.srcPort)>\(usDescription(ip.dst)):\(udp.dstPort)"

        if let flow = udpFlows[key] {
            flow.lastActive = Date()
            udpForwarded += 1
            if flow.ready, let connection = flow.connection {
                connection.send(content: Data(udp.payload), completion: .contentProcessed { _ in })
            } else {
                // v102：ready 前最多攒 64 个。原来无上限，网络抖动 / 中继切换时能积压几百个，
                // 一 ready 整批喷出去，语音听起来就是「先卡住、再连珠炮」。
                if flow.pending.count >= Self.udpPendingLimit {
                    flow.pending.removeFirst()
                    self.udpPendingDropped += 1
                }
                flow.pending.append(udp.payload)
            }
            return
        }

        guard let port = NWEndpoint.Port(rawValue: udp.dstPort) else { dropped += 1; return }
        if udpFlows.count >= Self.udpFlowLimit {
            // v102：一次性回收最久未活动的一批，别让流表无限长。
            let stalest = udpFlows.values.sorted { $0.lastActive < $1.lastActive }.prefix(32)
            for old in stalest {
                old.connection?.cancel()
                udpFlows.removeValue(forKey: old.key)
            }
        }
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = true
        let flow = USUDPFlow(key: key, clientIP: ip.src, clientPort: udp.srcPort,
                             targetIP: ip.dst, targetPort: udp.dstPort)
        udpFlows[key] = flow
        udpForwarded += 1
        // v102u：首包也进 pending，统一由 ready 后冲刷；旧代码在 connection.start 前就 send，
        // 连接未就绪时首包可能被丢弃（语音首句/首包丢失）。
        flow.pending.append(udp.payload)

        let connection = NWConnection(host: NWEndpoint.Host(usDescription(ip.dst)), port: port, using: parameters)
        flow.connection = connection
        connection.stateUpdateHandler = { [weak self, weak flow] state in
            guard let self, let flow else { return }
            self.queue.async {
                switch state {
                case .ready:
                    flow.ready = true
                    for datagram in flow.pending {
                        connection.send(content: Data(datagram), completion: .contentProcessed { _ in })
                    }
                    flow.pending.removeAll()
                    self.pumpUDP(flow)
                case .failed, .cancelled:
                    flow.connection = nil
                    self.udpFlows.removeValue(forKey: flow.key)
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func pumpUDP(_ flow: USUDPFlow) {
        guard let connection = flow.connection, flow.ready else { return }
        connection.receiveMessage { [weak self, weak flow] data, _, isComplete, error in
            guard let self, let flow else { return }
            self.queue.async {
                if let data, !data.isEmpty {
                    flow.lastActive = Date()
                    var payload = [UInt8](data)
                    if flow.targetPort == 53 {
                        USDNSMap.parse(payload)
                        // v64：AAAA 空答，堵掉 IPv6 死路（见 stripAAAA 注释）。
                        if let patched = USDNSMap.stripAAAA(payload) { payload = patched }
                    }
                    let udpBytes = USUDP.build(src: flow.targetIP, srcPort: flow.targetPort,
                                               dst: flow.clientIP, dstPort: flow.clientPort,
                                               payload: payload)
                    self.write([USIP.build(src: flow.targetIP, dst: flow.clientIP, proto: USProto.udp, payload: udpBytes)])
                }
                // v102（评审 CRITICAL）：UDP 的 `receiveMessage` 每收到**一个数据报**就回调一次，
                // `isComplete` 只表示「这条数据报收完整了」，不代表连接结束（TCP 才需要按它断开）。
                // 原来这里把 isComplete 也当成断连，于是每收一个上行包就 cancel 掉 socket：
                // 微信语音 20ms 一包，全程在「建连 → 断连 → 再建连」，表现出来就是通话卡顿、
                // 偶尔断音，且 UDP 转发数看着正常。只有真出错才断。
                if error != nil {
                    flow.connection?.cancel()
                    flow.connection = nil
                    self.udpFlows.removeValue(forKey: flow.key)
                    return
                }
                self.pumpUDP(flow)
            }
        }
    }

    // MARK: 定时

    private func tick() {
        let now = Date()
        for session in Array(tcpSessions.values) {
            if now.timeIntervalSince(session.lastActive) > Self.tcpIdle {
                resetSession(session)
                continue
            }
            // v67：上游的两种保险。先对冲（网关慢就同时起直连），再硬超时（到点给客户端 RST 快速失败）。
            if !session.ready, session.connection != nil, now > session.hedgeAt, session.hedge == nil {
                session.hedgeAt = .distantFuture
                startHedgeDirect(session)
            }
            if !session.ready, now > session.upstreamDeadline {
                // v68：先别 RST。网关没通、还没试过直连的，转直连再给一个窗口；两条都不通才放弃。
                // v67 一到 5 秒就 RST，QQ 的长连接被打断后 App 就显示「无网络」。
                if session.triedGateway, !session.usingDirect, session.directAttempts < 1 {
                    session.directAttempts += 1
                    session.triedGateway = false
                    session.hedge?.cancel()
                    session.hedge = nil
                    session.connection?.cancel()
                    session.connection = nil
                    session.upstreamDeadline = now.addingTimeInterval(Self.upstreamTimeout)
                    ProxyLog.info("USUP 网关没通，转直连重试 \(usDescription(session.targetIP)):\(session.targetPort)")
                    connectDirect(session)
                } else {
                    ProxyLog.error("USUP 放弃 \(usDescription(session.targetIP)):\(session.targetPort)"
                        + "（\(session.directAttempts > 0 ? "网关与直连都没通" : "没通")），回 RST")
                    resetSession(session)
                }
                continue
            }
            guard !session.unacked.isEmpty else { continue }
            var remaining: [(seq: UInt32, bytes: [UInt8], at: Date, tries: Int)] = []
            for var entry in session.unacked {
                if now.timeIntervalSince(entry.at) >= Self.retransmitAfter {
                    if entry.tries >= Self.maxRetries {
                        resetSession(session)
                        remaining.removeAll()
                        break
                    }
                    entry.tries += 1
                    entry.at = now
                    let segment = makeTCPSegment(session: session,
                                                 flags: USFlag.ack | USFlag.psh,
                                                 seq: entry.seq,
                                                 ack: session.clientNext,
                                                 payload: entry.bytes)
                    write([segment])
                }
                remaining.append(entry)
            }
            session.unacked = remaining
        }
        for flow in Array(udpFlows.values) where now.timeIntervalSince(flow.lastActive) > Self.udpIdle {
            flow.connection?.cancel()
            flow.connection = nil
            udpFlows.removeValue(forKey: flow.key)
        }
    }
}
