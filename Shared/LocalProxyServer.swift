import Foundation
import Network

public enum ProxyServerError: LocalizedError {
    case invalidPort
    case listenerFailed

    public var errorDescription: String? {
        switch self {
        case .invalidPort:
            return "本地代理端口不合法"
        case .listenerFailed:
            return "本地代理监听启动失败"
        }
    }
}


/// 流量计量：分「走网关（免流）」与「没走网关（计费）」两条账，再按来源拆成代理路径与用户态栈。
/// 计数发生在真正转发字节的地方，所以它就是「这条隧道自己转了多少流量」，不含系统其它进程。
public final class TrafficMeter {
    public static let shared = TrafficMeter()

    public enum Lane { case proxy, stack }

    private let lock = NSLock()
    private var proxyGatewayBytes = 0
    private var proxyDirectBytes = 0
    private var stackGatewayBytes = 0
    private var stackDirectBytes = 0
    private var since = Date()

    public func add(_ bytes: Int, gateway: Bool, lane: Lane) {
        guard bytes > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        switch (lane, gateway) {
        case (.proxy, true): proxyGatewayBytes += bytes
        case (.proxy, false): proxyDirectBytes += bytes
        case (.stack, true): stackGatewayBytes += bytes
        case (.stack, false): stackDirectBytes += bytes
        }
    }

    public var gatewayBytes: Int { lock.lock(); defer { lock.unlock() }; return proxyGatewayBytes + stackGatewayBytes }
    public var directBytes: Int { lock.lock(); defer { lock.unlock() }; return proxyDirectBytes + stackDirectBytes }
    public var proxyGateway: Int { lock.lock(); defer { lock.unlock() }; return proxyGatewayBytes }
    public var stackGateway: Int { lock.lock(); defer { lock.unlock() }; return stackGatewayBytes }
    public var startedAt: Date { lock.lock(); defer { lock.unlock() }; return since }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        proxyGatewayBytes = 0
        proxyDirectBytes = 0
        stackGatewayBytes = 0
        stackDirectBytes = 0
        since = Date()
    }
}

/// 字节数转人话。
public enum TrafficFormat {
    public static func bytes(_ value: Int) -> String {
        guard value > 0 else { return "0 B" }
        let d = Double(value)
        if value < 1024 { return "\(value) B" }
        if d < 1024 * 1024 { return String(format: "%.1f KB", d / 1024) }
        if d < 1024 * 1024 * 1024 { return String(format: "%.1f MB", d / 1024 / 1024) }
        return String(format: "%.2f GB", d / 1024 / 1024 / 1024)
    }
}

/// 免流网关选择器：记住上一个可用的网关，下次优先用它，失败再顺次换。
final class GatewaySelector {
    private let servers: [GatewayEndpoint]
    private let lock = NSLock()
    private var preferred = 0

    init(servers: [GatewayEndpoint]) {
        self.servers = servers
    }

    var isEmpty: Bool { servers.isEmpty }

    var currentName: String? {
        lock.lock()
        defer { lock.unlock() }
        guard servers.indices.contains(preferred) else { return servers.first?.name }
        return servers[preferred].name
    }

    /// 从上次成功的网关开始，按顺序给出候选列表。
    func ordered() -> [GatewayEndpoint] {
        lock.lock()
        defer { lock.unlock() }
        guard !servers.isEmpty else { return [] }
        let start = preferred % servers.count
        return Array(servers[start...]) + Array(servers[..<start])
    }

    func markGood(_ endpoint: GatewayEndpoint) {
        lock.lock()
        defer { lock.unlock() }
        if let index = servers.firstIndex(of: endpoint) {
            preferred = index
        }
    }
}

/// 本地 HTTP/HTTPS 代理。系统侧通过隧道配置的 `proxySettings` 把请求交给它：
/// - 命中免流网关：先连网关，用 `CONNECT <免流主机>` 建隧道，再原样转发 TLS；
/// - 命中 `svpn.json` 改写规则：按模板改头后直连规则里的对端；
/// - 没命中：按原始目标直连透传。
public final class LocalProxyServer {

    private let config: ProxyConfig
    private let gateway: GatewayPolicy?
    /// 代理范围选「全部网页流量」时置 true：任何 CONNECT 都先走网关（整机出口），
    /// 不再只对 `svpn.json` 点名的域名生效。失败仍会回退直连。
    private let gatewayForAll: Bool
    private let selector: GatewaySelector?
    private let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.listener")
    private var listeners: [NWListener] = []
    private var sessions: [UUID: ProxySession] = [:]
    /// 已接受的客户端连接数，用于诊断展示。
    private(set) var connectionCount = 0
    /// 已成功绑定的监听地址。
    private(set) var boundHosts: [String] = []
    /// 最近一次握手成功的网关名。
    private(set) var activeGatewayName = ""

    /// 启动预热/诊断也能点亮「当前网关」。
    public func markActiveGateway(_ name: String) {
        queue.async { [weak self] in self?.activeGatewayName = name }
    }

    public init(config: ProxyConfig, gateway: GatewayPolicy? = nil, gatewayForAll: Bool = false) {
        self.config = config
        self.gateway = gateway
        self.gatewayForAll = gatewayForAll
        self.selector = gateway.map { GatewaySelector(servers: $0.servers) }
        GatewaySlot.shared.configure(capacity: 8 * max(1, gateway?.servers.count ?? 1))
    }

    /// 先绑 `127.0.0.1`：这个地址在任何时刻都存在，隧道设置下发之前就能用。
    public func start(completion: @escaping (Bool) -> Void) {
        startListener(host: TunnelConstants.listenHost, completion: completion)
    }

    /// 隧道地址（198.18.0.1）要等 `setTunnelNetworkSettings` 生效后才存在，因此单独提供。
    public func bindTunnelAddress(completion: @escaping (Bool) -> Void) {
        startListener(host: TunnelConstants.tunnelAddress, completion: completion)
    }

    public func stop() {
        for listener in listeners {
            listener.cancel()
        }
        listeners.removeAll()
        queue.sync {
            for session in sessions.values {
                session.close()
            }
            sessions.removeAll()
        }
        ProxyLog.info("本地代理已停止")
    }

    // MARK: - 监听

    private func startListener(host: String, completion: @escaping (Bool) -> Void) {
        guard let port = NWEndpoint.Port(rawValue: TunnelConstants.listenPort) else {
            completion(false)
            return
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: port
        )

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            ProxyLog.error("创建监听器失败 \(host):\(port)：\(error.localizedDescription)")
            completion(false)
            return
        }

        let once = OnceFlag()
        // 端口被上一次残留实例占住时监听器会停在 waiting，永不 ready。
        // 这里给 3 秒上限：超时就按「未就绪」回调，隧道照常启动，诊断里能看到原因。
        queue.asyncAfter(deadline: .now() + 3) {
            once.run {
                ProxyLog.error("监听 \(host):\(TunnelConstants.listenPort) 3 秒未就绪，按失败处理")
                completion(false)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.boundHosts.append(host)
                ProxyLog.info("本地代理已监听 \(host):\(TunnelConstants.listenPort)")
                once.run { completion(true) }
            case .failed(let error):
                ProxyLog.error("本地代理监听 \(host) 失败：\(error.localizedDescription)")
                once.run { completion(false) }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        listeners.append(listener)
    }

    /// 网关出口统计：成功建隧道的条数、最近一次成功时间。
    private(set) var gatewaySuccessCount = 0
    private(set) var gatewayFailureCount = 0
    private(set) var lastGatewayOKAt: Date?

    /// 诊断文案：网关并发占用（软上限，超了照样走）。
    var gatewaySlotText: String {
        let snap = GatewaySlot.shared.snapshot()
        let over = snap.oversubscribed > 0 ? "，超发 \(snap.oversubscribed) 次" : ""
        return "并发 \(snap.count)/\(snap.capacity)\(over)（\(snap.detail)）"
    }

    var gatewayExitsText: String {
        let last: String
        if let at = lastGatewayOKAt {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            last = f.string(from: at)
        } else {
            last = "无"
        }
        return "成功 \(gatewaySuccessCount) / 失败 \(gatewayFailureCount)，最近成功 \(last)"
    }

    private func accept(_ connection: NWConnection) {
        let session = ProxySession(
            client: connection,
            config: config,
            gateway: gateway,
            gatewayForAll: gatewayForAll,
            selector: selector,
            onClose: { [weak self] id in
                self?.queue.async { self?.sessions.removeValue(forKey: id) }
            },
            onGatewaySuccess: { [weak self] name in
                self?.queue.async {
                    self?.activeGatewayName = name
                    self?.gatewaySuccessCount += 1
                    self?.lastGatewayOKAt = Date()
                }
            },
            onGatewayFailure: { [weak self] in
                self?.queue.async { self?.gatewayFailureCount += 1 }
            }
        )
        connectionCount += 1
        queue.async { self.sessions[session.id] = session }
        session.start()
    }
}

/// 只执行一次的回调保护：NWListener 的状态可能连续变化，避免完成后重复调用。
final class OnceFlag {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        body()
    }
}

/// 网关对「非白名单目标」的态度缓存。
/// 只要有一条连接被明确拒绝，后面 2 分钟内的同类连接就不再逐条试 5 个网关，
/// 直接直连并把原因写进日志——否则每条连接都要先耗掉一串握手。
final class GatewayHealth {
    static let shared = GatewayHealth()
    private let lock = NSLock()
    private var rejectedAt: Date?
    private var reason = ""

    func noteRejected(_ text: String) {
        lock.lock()
        rejectedAt = Date()
        reason = text
        lock.unlock()
    }

    /// 非 nil 表示应跳过网关，值是要写进日志的原因。
    func skipReason() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let at = rejectedAt else { return nil }
        if Date().timeIntervalSince(at) > 120 {
            rejectedAt = nil
            reason = ""
            return nil
        }
        return reason.isEmpty ? "网关不接非白名单目标" : reason
    }
}

/// 网关并发登记（v38 起是软限制，不是闸门）。
/// 旧版按「一次只放行一条」把这里写成单通道，那条结论来自 11-29 的误测；
/// 2026-11-30 10:00 重测：同一网关并发 1/2/4/8/16/32 条全 200，六网关并行全 200，
/// 单条下载 65 Mbps。所以现在只登记并发数、超了照样放行，绝不再因为「通道被占」回退直连。
final class GatewaySlot {
    static let shared = GatewaySlot()

    private let lock = NSLock()
    private var holders: [UUID: (label: String, since: Date)] = [:]
    private var lastMatchedAt: Date?
    private var capacity = 16
    private(set) var oversubscribed = 0

    /// 每网关 8 条 × 网关数量（至少 8）。
    func configure(capacity: Int) {
        lock.lock(); defer { lock.unlock() }
        self.capacity = max(8, capacity)
    }

    func snapshot() -> (count: Int, capacity: Int, oversubscribed: Int, detail: String) {
        lock.lock(); defer { lock.unlock() }
        let detail = holders.values
            .sorted { $0.since < $1.since }
            .prefix(4)
            .map { $0.label }
            .joined(separator: "、")
        return (holders.count, capacity, oversubscribed, detail.isEmpty ? "无" : detail)
    }

    /// 一律放行，只做登记与超发计数。`matched` = 规则域名（云盘）本来的出口。
    @discardableResult
    func tryAcquire(_ id: UUID, matched: Bool, label: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if matched { lastMatchedAt = Date() }
        if holders.count >= capacity { oversubscribed += 1 }
        holders[id] = (label, Date())
        return true
    }

    func release(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        holders.removeValue(forKey: id)
    }
}

/// 单条客户端连接：读头 → 分流（网关 / 改写 / 直连）→ 转发。
final class ProxySession {

    let id = UUID()

    private let client: NWConnection
    private let config: ProxyConfig
    private let gateway: GatewayPolicy?
    private let selector: GatewaySelector?
    private let onClose: (UUID) -> Void
    private let onGatewaySuccess: (String) -> Void
    private let onGatewayFailure: () -> Void
    /// 代理范围=全部网页流量时，任何 CONNECT 都交给网关。
    private let gatewayForAll: Bool
    /// 这条连接在规则表里本来就走网关（云盘域名）：这类连接失败时不能污染「网关不接外站」的判断。
    private var ruleMatchedGateway = false
    /// 回退直连的原因，写进 TRAFFIC 行，避免「全是直连却不知道为什么」。
    private var exitReason = ""
    /// 上一次网关失败的具体原因（拒绝码 / 无响应 / 超时）。
    private var lastGatewayNote = ""
    /// 网关应答单独缓冲：`pending` 里存着客户端自己的请求头，
    /// 两个缓冲混在一起会把「客户端头」当成「网关应答」来解析（状态永远解析不出来）。
    private var gatewayInbox = Data()
    /// 走网关前已把客户端请求头从 `pending` 摘掉，回退直连时不能再按 head.byteCount 再切一次。
    private var headTrimmedFromPending = false
    /// 是否已在网关并发表里登记，关会话/回退时要还回去。
    private var holdsGatewaySlot = false
    private let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.session")

    private var upstream: NWConnection?
    private var pending = Data()
    private var isClosed = false
    private var isUpstreamReady = false
    private var timeoutWork: DispatchWorkItem?
    private var targetDescription = ""
    private var realHost = ""
    private var realPort = 443
    /// 这条连接是什么时候进来的，用于流量日志里的耗时。
    private let startedAt = Date()
    /// 同一连接只记一条 TRAFFIC，避免网关重试导致重复。
    private var loggedTraffic = false

    /// 上游建连超时：免流 IP 在非联通网络里往往不可达，没有超时会一直挂着。
    private static let connectTimeout: TimeInterval = 10

    init(client: NWConnection,
         config: ProxyConfig,
         gateway: GatewayPolicy?,
         gatewayForAll: Bool,
         selector: GatewaySelector?,
         onClose: @escaping (UUID) -> Void,
         onGatewaySuccess: @escaping (String) -> Void,
         onGatewayFailure: @escaping () -> Void) {
        self.client = client
        self.config = config
        self.gateway = gateway
        self.gatewayForAll = gatewayForAll
        self.selector = selector
        self.onClose = onClose
        self.onGatewaySuccess = onGatewaySuccess
        self.onGatewayFailure = onGatewayFailure
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        client.start(queue: queue)
        readRequestHead()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if holdsGatewaySlot {
            GatewaySlot.shared.release(id)
            holdsGatewaySlot = false
        }
        timeoutWork?.cancel()
        timeoutWork = nil
        client.cancel()
        upstream?.cancel()
        upstream = nil
        onClose(id)
    }

    // MARK: - 读请求头

    private func readRequestHead() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.pending.append(data)
            }

            if let length = HTTPHeadParser.headerBlockLength(in: self.pending),
               let head = HTTPHeadParser.parse(self.pending.prefix(length)) {
                self.route(head)
                return
            }

            if self.pending.count > HTTPHeadParser.maxHeaderBytes || isComplete || error != nil {
                ProxyLog.error("请求头读取失败或超限，关闭会话")
                self.close()
                return
            }
            self.readRequestHead()
        }
    }

    // MARK: - 分流

    private func route(_ head: HTTPRequestHead) {
        let isConnect = head.method.uppercased() == "CONNECT"

        let destination: (host: String, port: Int)
        if isConnect {
            destination = TemplateExpander.splitAuthority(head.target, defaultPort: 443)
        } else if let absolute = RuleEngine.parseAbsoluteForm(head.target, defaultPort: 80) {
            destination = absolute
        } else {
            let hostHeader = head.headers.first { $0.name.caseInsensitiveCompare("Host") == .orderedSame }?.value ?? ""
            destination = TemplateExpander.splitAuthority(hostHeader, defaultPort: 80)
        }

        realHost = destination.host
        realPort = destination.port

        var decision = RuleEngine.decide(host: destination.host,
                                        port: destination.port,
                                        isConnect: isConnect,
                                        config: config,
                                        gateway: gateway)
        ruleMatchedGateway = decision.mode == .gateway
        // 全局代理模式：没命中规则的 CONNECT 也交给网关。
        // 但若刚刚已经确认该网关不接非白名单目标，就不再逐条重试，直接直连并写明原因。
        if decision.mode == .passthrough, isConnect, gatewayForAll, let gateway {
            let skip = GatewayHealth.shared.skipReason()
            if let skip {
                exitReason = skip
                ProxyLog.info("CONNECT \(destination.host):\(destination.port) → 直连（\(skip)）")
            } else {
                decision = RoutingDecision(upstreamHost: destination.host,
                                           upstreamPort: destination.port,
                                           template: config.core.https.first,
                                           deletedHeaderNames: [],
                                           scheme: .https,
                                           mode: .gateway,
                                           gateway: gateway)
            }
        }

        // v38：网关并发是软限制（实测单网关 32 条全 200），只登记不拦，不会再因为「通道被占」直连。
        if decision.mode == .gateway {
            holdsGatewaySlot = true
            GatewaySlot.shared.tryAcquire(id, matched: ruleMatchedGateway,
                                          label: "\(realHost):\(realPort)")
        }

        let label = isConnect ? "CONNECT" : head.method
        switch decision.mode {
        case .gateway:
            let gatewayName = decision.gateway?.name ?? ""
            ProxyLog.info("\(label) \(destination.host):\(destination.port) → 云盘网关（\(gatewayName)）")
            trimHeadFromPending(head)
            startGatewayAttempt(head: head, attempt: 0)
        case .rewrite:
            ProxyLog.info("\(label) \(destination.host):\(destination.port) → 改写 \(decision.authority)")
            connectDirect(decision: decision, head: head, isConnect: isConnect)
        case .passthrough:
            ProxyLog.info("\(label) \(destination.host):\(destination.port) → 直连 \(destination.host):\(destination.port)")
            connectDirect(decision: decision, head: head, isConnect: isConnect)
        }
    }

    // MARK: - 免流网关

    /// 把客户端请求头从 `pending` 摘掉，只留下头之后可能已经到达的字节（如管线化的 TLS 首包）。
    private func trimHeadFromPending(_ head: HTTPRequestHead) {
        guard !headTrimmedFromPending, pending.count >= head.byteCount else { return }
        pending = Data(pending.dropFirst(head.byteCount))
        headTrimmedFromPending = true
    }

    private func startGatewayAttempt(head: HTTPRequestHead, attempt: Int) {
        gatewayInbox.removeAll(keepingCapacity: true)
        guard let gateway, let selector else {
            exitReason = "网关未启用"
            ProxyLog.error("网关配置缺失，回退直连")
            connectPassthrough(head: head)
            return
        }

        let candidates = selector.ordered()
        guard attempt < candidates.count else {
            let reason = lastGatewayNote.isEmpty ? "网关握手失败" : lastGatewayNote
            exitReason = reason
            if holdsGatewaySlot {
                GatewaySlot.shared.release(id)
                holdsGatewaySlot = false
            }
            // 只有「本来不该走网关」的连接才说明网关不接外站；云盘域名失败是另一回事。
            if !ruleMatchedGateway {
                GatewayHealth.shared.noteRejected(reason)
            }
            onGatewayFailure()
            ProxyLog.error("\(gateway.name) 的 \(candidates.count) 个网关都连不上（\(reason)），回退直连 \(self.realHost):\(self.realPort)")
            connectPassthrough(head: head)
            return
        }

        let endpoint = candidates[attempt]
        targetDescription = "\(endpoint.name) \(endpoint.host):\(endpoint.port)"
        guard let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: endpoint.port)) else {
            startGatewayAttempt(head: head, attempt: attempt + 1)
            return
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        upstream = connection
        isUpstreamReady = false
        armTimeout(onTimeout: { [weak self] in
            guard let self else { return }
            self.lastGatewayNote = "网关 \(endpoint.name) 建连超时→直连"
            ProxyLog.error("网关 \(endpoint.name) 建连超时，换下一个")
            self.cancelUpstream()
            self.startGatewayAttempt(head: head, attempt: attempt + 1)
        })

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.disarmTimeout()
                self.sendGatewayHandshake(gateway: gateway, endpoint: endpoint, head: head, attempt: attempt)
            case .failed(let error):
                ProxyLog.error("网关 \(endpoint.name) 连接失败：\(error.localizedDescription)")
                self.cancelUpstream()
                self.startGatewayAttempt(head: head, attempt: attempt + 1)
            case .cancelled:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func sendGatewayHandshake(gateway: GatewayPolicy, endpoint: GatewayEndpoint, head: HTTPRequestHead, attempt: Int) {
        guard let upstream else { return }
        // 全局代理模式必须把「真实目标」写进 CONNECT：网关是通用 CONNECT 代理，
        // 固定写白名单域名会把所有站点都拽到云盘 CDN 上（v26「开启全局没网」的根因）。
        let connectHost = gatewayForAll ? realHost : gateway.pathHost
        let request = GatewayHandshake.connectRequest(pathHost: connectHost,
                                                      port: realPort,
                                                      delHost: gateway.delHost)
        ProxyLog.info("网关握手：\(endpoint.name) ← CONNECT \(connectHost):\(realPort)")

        upstream.send(content: request, completion: .contentProcessed { [weak self] error in
            guard let self, !self.isClosed else { return }
            if let error {
                ProxyLog.error("网关 \(endpoint.name) 握手发送失败：\(error.localizedDescription)")
                self.cancelUpstream()
                self.startGatewayAttempt(head: head, attempt: attempt + 1)
                return
            }
            self.readGatewayReply(gateway: gateway, endpoint: endpoint, head: head, attempt: attempt)
        })
    }

    private func readGatewayReply(gateway: GatewayPolicy, endpoint: GatewayEndpoint, head: HTTPRequestHead, attempt: Int) {
        guard let upstream else { return }
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.gatewayInbox.append(data)
            }
            if let length = HTTPHeadParser.headerBlockLength(in: self.gatewayInbox) {
                let reply = self.gatewayInbox.prefix(length)
                let status = GatewayHandshake.statusCode(in: reply)
                if status == 200 {
                    self.selector?.markGood(endpoint)
                    self.onGatewaySuccess(endpoint.name)
                    ProxyLog.info("网关 \(endpoint.name) 隧道建立成功")
                    self.logTraffic(exit: "网关 \(endpoint.name)")
                    self.finishGatewayTunnel(consumedBytes: length)
                } else {
                    let code = status.map(String.init) ?? "无法解析"
                    self.lastGatewayNote = "网关拒非白名单（\(code)）"
                    ProxyLog.error("网关 \(endpoint.name) 拒绝 CONNECT（状态 \(code)），换下一个")
                    self.cancelUpstream()
                    self.startGatewayAttempt(head: head, attempt: attempt + 1)
                }
                return
            }
            if isComplete || error != nil || self.gatewayInbox.count > 16 * 1024 {
                self.lastGatewayNote = "网关握手无响应"
                ProxyLog.error("网关 \(endpoint.name) 握手无响应，换下一个")
                self.cancelUpstream()
                self.startGatewayAttempt(head: head, attempt: attempt + 1)
                return
            }
            self.readGatewayReply(gateway: gateway, endpoint: endpoint, head: head, attempt: attempt)
        }
    }

    private func finishGatewayTunnel(consumedBytes: Int) {
        guard let upstream else { return }
        let leftover = gatewayInbox.dropFirst(consumedBytes)
        gatewayInbox.removeAll(keepingCapacity: false)
        let clientLeftover = pending
        pending.removeAll(keepingCapacity: false)
        client.send(content: HTTPRewriter.connectEstablishedResponse, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                ProxyLog.error("CONNECT 响应发送失败：\(error.localizedDescription)")
                self.close()
                return
            }
            self.sendLeftover(clientLeftover, to: upstream)
            self.sendLeftover(Data(leftover), to: upstream)
        })
    }

    /// 界面上那条「走了哪个网页、代理到哪个网关」就是这条。
    /// 格式：`TRAFFIC 目标host:port → 出口 耗时ms`
    private func logTraffic(exit: String) {
        guard !loggedTraffic else { return }
        loggedTraffic = true
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        let method = targetDescription.isEmpty ? "CONNECT" : targetDescription
        ProxyLog.info("TRAFFIC \(realHost):\(realPort) → \(exit) \(ms)ms（\(method)）")
    }

    private func cancelUpstream() {
        timeoutWork?.cancel()
        timeoutWork = nil
        upstream?.cancel()
        upstream = nil
        isUpstreamReady = false
    }

    // MARK: - 直连 / 改写

    private func connectPassthrough(head: HTTPRequestHead) {
        let decision = RoutingDecision(upstreamHost: realHost,
                                       upstreamPort: realPort,
                                       template: config.core.https.first,
                                       deletedHeaderNames: [],
                                       scheme: realPort == 443 ? .https : .http,
                                       mode: .passthrough)
        connectDirect(decision: decision, head: head, isConnect: head.method.uppercased() == "CONNECT")
    }

    private func connectDirect(decision: RoutingDecision, head: HTTPRequestHead, isConnect: Bool) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: decision.upstreamPort)) else {
            close()
            return
        }

        targetDescription = decision.authority
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(decision.upstreamHost), port: port, using: parameters)
        upstream = connection
        armTimeout(onTimeout: { [weak self] in
            guard let self, !self.isClosed else { return }
            ProxyLog.error("上游 \(self.targetDescription) 连接超时（\(Int(Self.connectTimeout)) 秒）")
            self.close()
        })

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.disarmTimeout()
                self.handleUpstreamReady(decision: decision, head: head, isConnect: isConnect)
            case .failed(let error):
                ProxyLog.error("上游 \(self.targetDescription) 连接失败：\(error.localizedDescription)")
                self.close()
            case .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func handleUpstreamReady(decision: RoutingDecision, head: HTTPRequestHead, isConnect: Bool) {
        guard let upstream else { return }

        logTraffic(exit: {
            switch decision.mode {
            case .gateway: return "网关 \(decision.gateway?.name ?? "-")"
            case .rewrite: return "改写 \(decision.authority)"
            case .passthrough: return exitReason.isEmpty ? "直连" : "直连（\(exitReason)）"
            }
        }())

        let consumed = headTrimmedFromPending ? 0 : head.byteCount
        let leftover = pending.dropFirst(consumed)
        pending.removeAll(keepingCapacity: false)

        if isConnect {
            // TLS 透传：改写的只是对端地址，握手报文原样转发（SNI 仍是原域名）。
            client.send(content: HTTPRewriter.connectEstablishedResponse, completion: .contentProcessed { [weak self] error in
                if let error {
                    ProxyLog.error("CONNECT 响应发送失败：\(error.localizedDescription)")
                    self?.close()
                    return
                }
                self?.sendLeftover(Data(leftover), to: upstream)
            })
            return
        }

        let payload: Data
        if decision.isPassThrough {
            payload = HTTPRewriter.passThrough(original: head)
        } else {
            payload = HTTPRewriter.rewrite(
                original: head,
                template: decision.template,
                authority: decision.authority,
                deletedHeaderNames: decision.deletedHeaderNames
            )
        }

        upstream.send(content: payload, completion: .contentProcessed { [weak self] error in
            if let error {
                ProxyLog.error("请求发送失败：\(error.localizedDescription)")
                self?.close()
                return
            }
            self?.sendLeftover(Data(leftover), to: upstream)
        })
    }

    private func sendLeftover(_ data: Data, to target: NWConnection) {
        guard !isClosed else { return }
        if data.isEmpty {
            startRelay()
            return
        }
        target.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                ProxyLog.error("剩余数据转发失败：\(error.localizedDescription)")
                self.close()
                return
            }
            self.startRelay()
        })
    }

    // MARK: - 超时与透传

    private func armTimeout(onTimeout: @escaping () -> Void) {
        timeoutWork?.cancel()
        let work = DispatchWorkItem(block: onTimeout)
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + Self.connectTimeout, execute: work)
    }

    private func disarmTimeout() {
        isUpstreamReady = true
        timeoutWork?.cancel()
        timeoutWork = nil
    }

    private func startRelay() {
        guard let upstream else { return }
        relay(from: client, to: upstream)
        relay(from: upstream, to: client)
    }

    private func relay(from source: NWConnection, to target: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                // 双向都在这条 relay 上，按这条会话有没有占着网关分账。
                TrafficMeter.shared.add(data.count, gateway: self.holdsGatewaySlot, lane: .proxy)
                target.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if let sendError {
                        ProxyLog.error("透传失败：\(sendError.localizedDescription)")
                        self.close()
                        return
                    }
                    self.relay(from: source, to: target)
                })
            } else if isComplete || error != nil {
                self.close()
            } else {
                self.relay(from: source, to: target)
            }
        }
    }
}
