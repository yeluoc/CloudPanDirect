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
    private var settingsApplied = false
    private var lastErrorText: String?
    private var scope: ProxyScope = .matched
    private var proxyAddressInUse = TunnelConstants.listenHost
    private var gatewayPolicy: GatewayPolicy?
    private var addressMode: ProxyAddressMode = .loopback
    /// 是否正在接管默认路由。看门狗回退后置 false。
    private var routingEnabled = true
    /// 是否因「代理没被采纳」而自动回退过。
    private var autoReverted = false
    /// 扩展自身的出网自检结果（接管路由时扩展的 socket 是否还能出去）。
    private var extProbeText = "未测"
    /// 扩展侧网关探测：白名单域名 vs 真实目标 的裸 CONNECT 状态。
    private var gatewayProbeText = "未测"
    /// 「云盘直连.apk」里 svpn.json 指的那条出口（明文 squid 220.181.7.1:443）探测结果。
    private var apkExitProbeText = "未测"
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
        routingEnabled = routingFromProvider
        gatewayPolicy = gatewayEnabledFromProvider ? ConfigStore.loadGateway() : nil
        if let gatewayPolicy {
            ProxyLog.info("免流出口：\(gatewayPolicy.name)（\(gatewayPolicy.servers.count) 个网关，CONNECT \(gatewayPolicy.pathHost)）")
        } else {
            ProxyLog.info("免流出口：未启用网关，走 svpn.json 改头直连")
        }

        let server = LocalProxyServer(config: config, gateway: gatewayPolicy, gatewayForAll: scope == .all)
        proxyServer = server

        // 代理地址固定用 127.0.0.1：loopback 不参与路由，任何时刻都能连上；
        // 隧道地址 198.18.0.1 在接管默认路由后反而会被路由进隧道，投递不到监听端口。
        addressMode = .loopback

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
                self.startPacketCounter()
                self.startLeakWatchdog()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    self.probeOutbound()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                    self.probeGatewaySides()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                    self.probeApkExit()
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
            "fullTunnel": routingEnabled,
            "autoReverted": autoReverted,
            "extProbe": extProbeText,
            "gatewayProbe": gatewayProbeText,
            "apkExitProbe": apkExitProbeText,
            "gatewaySlot": proxyServer?.gatewaySlotText ?? "未就绪",
            "gatewayExits": proxyServer?.gatewayExitsText ?? "未就绪",
            "webSynLeaked": webSynCount,
            "udpPackets": udpPacketCount,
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

    /// 接管默认路由 + 全域名代理。差别只在「哪些 CONNECT 交给免流网关」由 `scope` 决定：
    /// `.all` 全走网关，`.matched` 只有规则域名走网关、其余由代理直连。
    private func makeNetworkSettings(config: ProxyConfig,
                                     scope: ProxyScope,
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
        _ = scope
        settings.proxySettings = proxy

        return settings
    }

    private func applySettings(proxyHost: String, completion: @escaping (Error?) -> Void) {
        let settings = makeNetworkSettings(config: activeConfig,
                                           scope: scope,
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
    /// APK 里 `assets/svpn.json` 指定的出口：明文 squid 代理 `220.181.7.1:443`，
    /// https 侧首行末尾注入 `@hydownload.pan.wo.cn` 并删掉 Host / X-Online-Host；
    /// http 侧再加 `Host: 153.3.236.22` 与 `X-T5-Auth: 683556433`。
    /// 这里把这几种形态各发一遍，看联通网内到底认哪一种。
    private func probeApkExit() {
        let host = "220.181.7.1"
        let cases: [(String, String)] = [
            ("GET pan+Host", "GET http://hydownload.pan.wo.cn/ HTTP/1.1\r\nHost: hydownload.pan.wo.cn\r\nConnection: close\r\nUser-Agent: probe\r\n\r\n"),
            ("GET baidu@pan", "GET http://www.baidu.com/@hydownload.pan.wo.cn HTTP/1.1\r\nConnection: close\r\nUser-Agent: probe\r\n\r\n"),
            ("GET baidu+T5", "GET http://www.baidu.com/ HTTP/1.1\r\nHost: 153.3.236.22\r\nX-T5-Auth: 683556433\r\nConnection: close\r\nUser-Agent: probe\r\n\r\n"),
            ("CONNECT pan", "CONNECT hydownload.pan.wo.cn:443 HTTP/1.1\r\n\r\n"),
            ("CONNECT baidu@pan", "CONNECT www.baidu.com:443@hydownload.pan.wo.cn HTTP/1.1\r\n\r\n")
        ]
        let lock = NSLock()
        var results = [String](repeating: "", count: cases.count)
        var done = 0
        for (index, item) in cases.enumerated() {
            probeRaw(host: host, port: 443, payload: item.1) { code in
                lock.lock()
                results[index] = "\(item.0) \(code)"
                done += 1
                let finished = done == cases.count
                let text = results.filter { !$0.isEmpty }.joined(separator: " · ")
                lock.unlock()
                if finished {
                    self.apkExitProbeText = text
                    ProxyLog.info("PROBE APK 出口：\(text)")
                }
            }
        }
    }

    /// 裸 TCP 发一段明文，回第一行状态码（解析不出就回「非HTTP」，连不上回原因）。
    private func probeRaw(host: String, port: UInt16, payload: String, done: @escaping (String) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            done("端口非法")
            return
        }
        let once = OnceFlag()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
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
                connection.send(content: Data(payload.utf8), completion: .contentProcessed { error in
                    if error != nil {
                        finish("发送失败")
                        return
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, _ in
                        if let data, let status = GatewayHandshake.statusCode(in: data) {
                            finish("\(status)")
                        } else {
                            finish(isComplete ? "断开" : "非HTTP")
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

    private func probeGatewaySides() {
        guard let policy = gatewayPolicy, let endpoint = policy.servers.first else {
            gatewayProbeText = "未启用网关"
            return
        }
        probeHandshake(endpoint: endpoint, target: policy.pathHost) { [weak self] own in
            guard let self else { return }
            self.probeHandshake(endpoint: endpoint, target: "www.baidu.com") { foreign in
                self.gatewayProbeText = "白名单 \(own) · 真实目标 \(foreign)"
                ProxyLog.info("PROBE 网关 \(endpoint.name)：白名单 \(own) / 真实目标 \(foreign)")
            }
        }
    }

    private func probeHandshake(endpoint: GatewayEndpoint, target: String, done: @escaping (String) -> Void) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: endpoint.port)) else {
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
                let request = GatewayHandshake.connectRequest(pathHost: target, port: 443, delHost: true)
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
        let connections = proxyServer?.connectionCount ?? 0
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
        guard packet.count >= 40 else { return false }
        let bytes = [UInt8](packet.prefix(40))
        guard bytes[0] >> 4 == 4 else { return false }
        let headerLength = Int(bytes[0] & 0x0F) * 4
        guard headerLength >= 20, bytes.count >= headerLength + 20 else { return false }
        guard bytes[9] == 6 else { return false }           // TCP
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