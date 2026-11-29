import Foundation
import Network
import NetworkExtension

/// v22：把扩展从 `NEPacketTunnelProvider`（整机接管的路由隧道）改成 `NEAppProxyProvider`（逐条流接管）。
///
/// 为什么要换：
/// - 路由隧道 + 系统代理只对「会读系统代理的网络栈」生效，Network.framework / QUIC / 自实现栈的流量
///   不走代理却仍被路由进隧道，扩展里没有用户态 TCP/IP 栈，只能丢包 → 一开就全网没网（v20/v21 实测：
///   代理连接 3 条，隧道内网页 SYN 32 个）。
/// - App 代理拿到的是一条条已经建好的 flow（TCP / UDP），我们逐条决定走网关还是直连，
///   **不接管任何 IP 路由**，所以其它流量永远不受影响，不可能再把手机搞没网。
///
/// 免流怎么落：TCP 443 的 flow 先读第一段字节，从 TLS ClientHello 里取 SNI（80 端口取 Host 头），
/// 命中规则域名（或「全部站点走免流网关」打开时任意域名）就用 `CONNECT host:443` 把这条流接到联通网关，
/// TLS 仍然端到端；否则直接把这条流接到原目标地址。
///
/// 文件名沿用 `PacketTunnelProvider.swift`，只是为了避免动 Xcode 工程文件；类名与 NSExtension 主类已改成
/// `AppProxyProvider`。
final class AppProxyProvider: NEAppProxyProvider {

    private var config: ProxyConfig = .fallback
    private var policy: GatewayPolicy?
    private var gatewaySelector: GatewaySelector?
    private var scope: ProxyScope = .matched
    private var startedAt = Date()
    private var lastErrorText: String?

    private var tcpFlows = 0
    private var udpFlows = 0
    private var gatewayFlows = 0
    private var directFlows = 0
    private var failedFlows = 0
    private var extProbeText = "未测"
    private var loggedTraffic = Set<String>()

    private static let dialTimeout: TimeInterval = 12
    /// 首包最多等这么久：要拿 SNI 判断走哪条出口。
    private static let peekTimeout: TimeInterval = 3

    override func startProxy(options: [String: Any]?, completionHandler: @escaping (Error?) -> Void) {
        config = ConfigStore.load()
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            ProxyLog.error("配置校验失败：\(issues.joined(separator: "; "))")
            completionHandler(TunnelError.invalidConfig(issues))
            return
        }
        scope = scopeFromProvider
        policy = gatewayEnabledFromProvider ? ConfigStore.loadGateway() : nil
        gatewaySelector = policy.map { GatewaySelector(servers: $0.servers) }
        if let policy {
            ProxyLog.info("逐流接管已启动：范围=\(scope.displayName)，改写域名=\(config.matchHosts.joined(separator: ","))，免流出口=\(policy.name)（\(policy.servers.count) 个网关，CONNECT \(policy.pathHost):443）")
        } else {
            ProxyLog.info("逐流接管已启动：范围=\(scope.displayName)，改写域名=\(config.matchHosts.joined(separator: ","))，免流出口=未启用")
        }
        ProxyLog.info("逐流接管：不接管任何 IP 路由，只按流决定出口；UDP 原样透传")
        completionHandler(nil)

        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.probeOutbound()
        }
    }

    override func stopProxy(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        ProxyLog.info("逐流接管停止：原因 \(reason.rawValue)，累计 TCP \(tcpFlows) / UDP \(udpFlows)，网关 \(gatewayFlows) / 直连 \(directFlows) / 失败 \(failedFlows)")
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let payload: [String: Any] = [
            "running": true,
            "listenHost": "-",
            "listenPort": 0,
            "dns": config.core.dns.server,
            "name": config.name,
            "note": config.note,
            "packetCount": 0,
            "proxyConnections": tcpFlows + udpFlows,
            "settingsApplied": true,
            "fullTunnel": true,
            "autoReverted": false,
            "webSynLeaked": 0,
            "extProbe": extProbeText,
            "tcpFlows": tcpFlows,
            "udpFlows": udpFlows,
            "gatewayFlows": gatewayFlows,
            "directFlows": directFlows,
            "failedFlows": failedFlows,
            "scope": scope.rawValue,
            "matchHosts": config.matchHosts,
            "boundHosts": ["逐流接管"],
            "proxyAddressMode": ProxyAddressMode.loopback.rawValue,
            "gatewayEnabled": policy != nil,
            "gatewayName": policy?.name ?? "",
            "gatewayPathHost": policy?.pathHost ?? "",
            "gatewayServers": policy?.servers.map(\.name) ?? [],
            "activeGateway": gatewayFlows > 0 ? (gatewaySelector?.currentName ?? "") : "",
            "uptimeSeconds": Int(Date().timeIntervalSince(startedAt)),
            "recentLog": ProxyLog.recentLines(limit: 40),
            "lastError": lastErrorText ?? ""
        ]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        completionHandler?(data)
    }

    // MARK: - 分流入口

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        if let tcp = flow as? NEAppProxyTCPFlow {
            tcpFlows += 1
            handleTCP(tcp)
            return true
        }
        if let udp = flow as? NEAppProxyUDPFlow {
            udpFlows += 1
            handleUDP(udp)
            return true
        }
        ProxyLog.error("收到不支持的流类型：\(type(of: flow))")
        return false
    }

    // MARK: - TCP

    private func handleTCP(_ flow: NEAppProxyTCPFlow) {
        let target = Self.endpoint(of: flow.remoteEndpoint)
        flow.open(withLocalEndpoint: nil) { [weak self] error in
            guard let self else { return }
            if let error {
                self.fail(flow, "open 失败：\(error.localizedDescription)")
                return
            }
            self.peekAndRoute(flow, target: target, peeked: Data())
        }
    }

    /// 先读一段字节拿 SNI / Host，再决定出口。超时就按「没有主机名」处理（直接连原目标）。
    private func peekAndRoute(_ flow: NEAppProxyTCPFlow, target: Target, peeked: Data) {
        var done = false
        func once(_ data: Data) {
            guard !done else { return }
            done = true
            route(flow, target: target, peeked: peeked + data)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.peekTimeout) { once(Data()) }
        flow.readData { [weak self] data, error in
            guard self != nil else { return }
            if let error {
                ProxyLog.error("读首包失败 \(target.host):\(target.port)：\(error.localizedDescription)")
            }
            once(data ?? Data())
        }
    }

    private func route(_ flow: NEAppProxyTCPFlow, target: Target, peeked: Data) {
        let hostFromStream = Self.hostName(in: peeked, port: target.port)
        let host = hostFromStream ?? target.host
        let wantsGateway = shouldUseGateway(host: host, hasHostName: hostFromStream != nil, port: target.port)

        if wantsGateway, let selector = gatewaySelector {
            dialGateway(selector: selector, index: 0, flow: flow, target: target,
                        hostForConnect: host, peeked: peeked)
        } else {
            dialDirect(flow, target: target, peeked: peeked, reason: wantsGateway ? "网关未启用" : "未命中规则")
        }
    }

    /// 「全部站点走免流网关」打开时，只要拿到主机名就交给网关；否则只有命中规则域名才交给网关。
    private func shouldUseGateway(host: String, hasHostName: Bool, port: UInt16) -> Bool {
        guard policy != nil else { return false }
        guard port == 443 || port == 80 else { return false }
        if scope == .all { return hasHostName }
        let lowered = host.lowercased()
        return config.matchHosts.contains { rule in
            lowered == rule || lowered.hasSuffix("." + rule)
        }
    }

    private func dialGateway(selector: GatewaySelector, index: Int, flow: NEAppProxyTCPFlow,
                             target: Target, hostForConnect: String, peeked: Data) {
        let ordered = selector.ordered()
        guard index < ordered.count else {
            dialDirect(flow, target: target, peeked: peeked, reason: "网关全部失败")
            return
        }
        let endpoint = ordered[index]
        guard let port = Network.NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else {
            dialGateway(selector: selector, index: index + 1, flow: flow, target: target,
                        hostForConnect: hostForConnect, peeked: peeked)
            return
        }
        let started = Date()
        let connection = NWConnection(host: Network.NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "com.zaka.baidudirect.gw.\(index)")

        var finished = false
        func next(_ note: String) {
            guard !finished else { return }
            finished = true
            connection.cancel()
            ProxyLog.error("网关 \(endpoint.name) 握手失败（\(note)），换下一个")
            dialGateway(selector: selector, index: index + 1, flow: flow, target: target,
                        hostForConnect: hostForConnect, peeked: peeked)
        }

        queue.asyncAfter(deadline: .now() + Self.dialTimeout) { next("超时") }

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // 关键：不写 Host 头。带 Host 的 CONNECT 一律被网关 403（v6 实测）。
                let handshake = "CONNECT \(hostForConnect):\(target.port) HTTP/1.1\r\n\r\n"
                connection.send(content: Data(handshake.utf8), completion: .contentProcessed { error in
                    if let error { next("发送失败 \(error.localizedDescription)"); return }
                    self.readGatewayReply(connection, queue: queue, started: started,
                                          flow: flow, target: target, peeked: peeked,
                                          endpoint: endpoint, selector: selector) {
                        next("应答异常")
                    }
                })
            case .failed(let error):
                next(error.localizedDescription)
            case .waiting(let error):
                next("等待中 \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readGatewayReply(_ connection: NWConnection, queue: DispatchQueue, started: Date,
                                  flow: NEAppProxyTCPFlow, target: Target, peeked: Data,
                                  endpoint: GatewayEndpoint, selector: GatewaySelector,
                                  onFailure: @escaping () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                ProxyLog.error("网关 \(endpoint.name) 读应答失败：\(error.localizedDescription)")
                onFailure()
                return
            }
            guard let data else {
                onFailure()
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            let firstLine = text.split(separator: "\r\n").first.map(String.init) ?? ""
            guard firstLine.contains(" 200") else {
                ProxyLog.error("网关 \(endpoint.name) 应答非 200：\(firstLine)")
                onFailure()
                return
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            selector.markGood(endpoint)
            self.gatewayFlows += 1
            self.relay(flow: flow, connection: connection, queue: queue,
                       peeked: peeked, leftover: Data(data.dropFirst(firstLine.utf8.count + 2)),
                       exitName: "网关 \(endpoint.name)", milliseconds: ms,
                       target: target)
        }
    }

    private func dialDirect(_ flow: NEAppProxyTCPFlow, target: Target, peeked: Data, reason: String) {
        guard let port = Network.NWEndpoint.Port(rawValue: target.port) else {
            fail(flow, "端口非法 \(target.port)")
            return
        }
        let started = Date()
        let connection = NWConnection(host: Network.NWEndpoint.Host(target.host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "com.zaka.baidudirect.direct")

        var finished = false
        queue.asyncAfter(deadline: .now() + Self.dialTimeout) {
            guard !finished else { return }
            finished = true
            connection.cancel()
            self.fail(flow, "直连 \(target.host):\(target.port) 超时（\(reason)）")
        }

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !finished else { return }
                finished = true
                self.directFlows += 1
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                self.relay(flow: flow, connection: connection, queue: queue, peeked: peeked,
                           leftover: Data(), exitName: "直连", milliseconds: ms, target: target)
            case .failed(let error):
                guard !finished else { return }
                finished = true
                self.fail(flow, "直连 \(target.host):\(target.port) 失败：\(error.localizedDescription)")
            case .waiting:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// 上游就绪后双向搬运，并记一条 TRAFFIC 日志。
    private func relay(flow: NEAppProxyTCPFlow, connection: NWConnection, queue: DispatchQueue,
                       peeked: Data, leftover: Data, exitName: String,
                       milliseconds: Int, target: Target) {
        let label = "\(target.host):\(target.port) → \(exitName)"
        logTraffic(label: label, milliseconds: milliseconds)

        var payload = Data()
        payload.append(peeked)
        payload.append(leftover)
        if !payload.isEmpty {
            connection.send(content: payload, completion: .contentProcessed { _ in })
        }

        pumpFlowToConnection(flow, connection)
        pumpConnectionToFlow(connection, flow)
    }

    private func pumpFlowToConnection(_ flow: NEAppProxyTCPFlow, _ connection: NWConnection) {
        flow.readData { [weak self] data, error in
            guard let self else { return }
            if let error {
                ProxyLog.error("读 App 数据失败：\(error.localizedDescription)")
                connection.cancel()
                flow.closeReadWithError(nil)
                return
            }
            guard let data, !data.isEmpty else {
                connection.send(content: nil, contentContext: .defaultMessage, isComplete: true,
                                completion: .contentProcessed { _ in })
                return
            }
            connection.send(content: data, completion: .contentProcessed { sendError in
                if sendError != nil {
                    flow.closeWriteWithError(sendError)
                    return
                }
                self.pumpFlowToConnection(flow, connection)
            })
        }
    }

    private func pumpConnectionToFlow(_ connection: NWConnection, _ flow: NEAppProxyTCPFlow) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                flow.write(data) { writeError in
                    if writeError != nil {
                        connection.cancel()
                        return
                    }
                    if isComplete || error != nil {
                        flow.closeReadWithError(nil)
                    } else {
                        self.pumpConnectionToFlow(connection, flow)
                    }
                }
            } else if isComplete || error != nil {
                flow.closeReadWithError(nil)
                connection.cancel()
            } else {
                self.pumpConnectionToFlow(connection, flow)
            }
        }
    }

    // MARK: - UDP（原样透传）

    private struct UDPTarget {
        let host: String
        let port: String
        var hostEndpoint: NWHostEndpoint { NWHostEndpoint(hostname: host, port: port) }
        var portValue: Network.NWEndpoint.Port { Network.NWEndpoint.Port(rawValue: UInt16(port) ?? 0) ?? .any }
    }

    private func handleUDP(_ flow: NEAppProxyUDPFlow) {
        flow.open(withLocalEndpoint: nil) { [weak self] error in
            guard let self else { return }
            if let error {
                self.fail(flow, "UDP open 失败：\(error.localizedDescription)")
                return
            }
            self.pumpUDP(flow, connection: nil, target: nil)
        }
    }

    private func pumpUDP(_ flow: NEAppProxyUDPFlow, connection: NWConnection?, target: UDPTarget?) {
        flow.readDatagrams { [weak self] datagrams, endpoints, error in
            guard let self else { return }
            if let error {
                ProxyLog.error("读 UDP 失败：\(error.localizedDescription)")
                flow.closeReadWithError(nil)
                return
            }
            guard let datagrams, !datagrams.isEmpty,
                  let endpoints, !endpoints.isEmpty,
                  let first = endpoints.first as? NWHostEndpoint else {
                flow.closeReadWithError(nil)
                return
            }
            let resolved = target ?? UDPTarget(host: first.hostname, port: first.port)
            let connection = connection ?? self.udpConnection(to: resolved, flow: flow)
            for (index, datagram) in datagrams.enumerated() {
                connection.send(content: datagram, contentContext: .defaultMessage, isComplete: true,
                                completion: .contentProcessed { _ in
                    if index >= endpoints.count {
                        ProxyLog.error("UDP 数据报多于目标地址，多余部分按首个目标发送")
                    }
                })
            }
            self.pumpUDP(flow, connection: connection, target: resolved)
        }
    }

    private func udpConnection(to target: UDPTarget, flow: NEAppProxyUDPFlow) -> NWConnection {
        let connection = NWConnection(host: Network.NWEndpoint.Host(target.host), port: target.portValue, using: .udp)
        connection.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                ProxyLog.error("UDP 上游失败：\(error.localizedDescription)")
            }
        }
        connection.start(queue: DispatchQueue(label: "com.zaka.baidudirect.udp"))
        pumpUDPBack(connection, flow: flow, target: target)
        return connection
    }

    private func pumpUDPBack(_ connection: NWConnection, flow: NEAppProxyUDPFlow, target: UDPTarget) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                ProxyLog.error("UDP 回程失败：\(error.localizedDescription)")
                return
            }
            if let data, !data.isEmpty {
                flow.writeDatagrams([data], sentBy: [target.hostEndpoint]) { _ in
                    self.pumpUDPBack(connection, flow: flow, target: target)
                }
            } else {
                self.pumpUDPBack(connection, flow: flow, target: target)
            }
        }
    }

    // MARK: - 工具

    private func fail(_ flow: NEAppProxyFlow, _ note: String) {
        failedFlows += 1
        lastErrorText = note
        ProxyLog.error(note)
        flow.closeReadWithError(nil)
        flow.closeWriteWithError(nil)
    }

    private func logTraffic(label: String, milliseconds: Int) {
        let line = "TRAFFIC \(label) \(milliseconds)ms"
        guard !loggedTraffic.contains(line) else { return }
        if loggedTraffic.count > 200 { loggedTraffic.removeAll() }
        loggedTraffic.insert(line)
        ProxyLog.info(line)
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
                ProxyLog.info("SELFTEST 扩展出网：\(http.statusCode) \(ms)ms")
            } else {
                self.extProbeText = "fail " + (error?.localizedDescription ?? "无响应")
                ProxyLog.error("SELFTEST 扩展出网失败：\(self.extProbeText)")
            }
        }.resume()
    }

    private var scopeFromProvider: ProxyScope {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let raw = dict?[TunnelConstants.proxyScopeKey], let value = ProxyScope.decode(raw) {
            return value
        }
        return .matched
    }

    private var gatewayEnabledFromProvider: Bool {
        let dict = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let value = dict?[TunnelConstants.gatewayEnabledKey] as? Bool {
            return value
        }
        return true
    }

    struct Target {
        let host: String
        let port: UInt16
    }

    /// `NEAppProxyTCPFlow.remoteEndpoint` 是 NetworkExtension 里的 `NWEndpoint`（ObjC 类，
    /// 实际对象是 `NWHostEndpoint`）。这个类型名与 Network 框架里的同名枚举冲突、写不出显式类型，
    /// 所以参数收 `Any`，进来先按 `NWHostEndpoint` 取主机名与端口。
    static func endpoint(of raw: Any) -> Target {
        if let host = raw as? NWHostEndpoint {
            let name = host.hostname.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return Target(host: name, port: UInt16(host.port) ?? 443)
        }
        let text = "\(raw)"
        if let colon = text.lastIndex(of: ":") {
            let name = String(text[text.startIndex..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return Target(host: name, port: UInt16(text[text.index(after: colon)...]) ?? 443)
        }
        return Target(host: text, port: 443)
    }

    /// 从首包判断主机名：443 走 TLS ClientHello 的 SNI，80 走 Host 头。
    static func hostName(in data: Data, port: UInt16) -> String? {
        guard !data.isEmpty else { return nil }
        if port == 80 || data.first != 0x16 {
            if let host = httpHost(in: data) { return host }
        }
        return tlsServerName(in: data) ?? httpHost(in: data)
    }

    static func httpHost(in data: Data) -> String? {
        guard data.count >= 5 else { return nil }
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        for line in head.split(separator: "\r\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("host:") else { continue }
            let value = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            let host = value.split(separator: ":").first.map(String.init) ?? value
            return host.isEmpty ? nil : host
        }
        return nil
    }

    /// 解析 TLS ClientHello 的 server_name 扩展。解析失败返回 nil（按直连处理）。
    static func tlsServerName(in data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count > 5, bytes[0] == 0x16 else { return nil }
        let recordLength = Int(bytes[3]) << 8 | Int(bytes[4])
        guard bytes.count >= 5 + min(recordLength, bytes.count - 5) else { return nil }
        guard bytes.count > 9, bytes[5] == 0x01 else { return nil }   // ClientHello

        var offset = 9
        func need(_ count: Int) -> Bool { offset + count <= bytes.count }
        guard need(2 + 32) else { return nil }
        offset += 2 + 32                                              // client_version + random
        guard need(1) else { return nil }
        let sessionIDLength = Int(bytes[offset]); offset += 1
        guard need(sessionIDLength) else { return nil }
        offset += sessionIDLength
        guard need(2) else { return nil }
        let cipherLength = Int(bytes[offset]) << 8 | Int(bytes[offset + 1]); offset += 2
        guard need(cipherLength) else { return nil }
        offset += cipherLength
        guard need(1) else { return nil }
        let compressionLength = Int(bytes[offset]); offset += 1
        guard need(compressionLength) else { return nil }
        offset += compressionLength
        guard need(2) else { return nil }
        let extensionsLength = Int(bytes[offset]) << 8 | Int(bytes[offset + 1]); offset += 2
        let extensionsEnd = min(bytes.count, offset + extensionsLength)

        while offset + 4 <= extensionsEnd {
            let type = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard offset + length <= extensionsEnd else { return nil }
            if type == 0x0000 {                                       // server_name
                var cursor = offset
                guard cursor + 2 <= offset + length else { return nil }
                let listLength = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
                cursor += 2
                let listEnd = min(cursor + listLength, offset + length)
                while cursor + 3 <= listEnd {
                    let nameType = bytes[cursor]
                    let nameLength = Int(bytes[cursor + 1]) << 8 | Int(bytes[cursor + 2])
                    cursor += 3
                    guard cursor + nameLength <= listEnd, nameType == 0 else {
                        cursor += nameLength
                        continue
                    }
                    let name = String(decoding: bytes[cursor..<(cursor + nameLength)], as: UTF8.self)
                    return name.isEmpty ? nil : name
                }
            }
            offset += length
        }
        return nil
    }
}

enum TunnelError: LocalizedError {
    case invalidConfig([String])

    var errorDescription: String? {
        switch self {
        case .invalidConfig(let issues):
            return "配置校验未通过：\n" + issues.joined(separator: "\n")
        }
    }
}