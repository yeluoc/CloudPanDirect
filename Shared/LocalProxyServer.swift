import Foundation
import Network

/// 免流网关选择器：记住上一个可用的网关，下次优先用它，失败再顺次换。
final class GatewaySelector {
    private let servers: [GatewayEndpoint]
    private let lock = NSLock()
    private var preferred = 0

    init(servers: [GatewayEndpoint]) {
        self.servers = servers
    }

    var isEmpty: Bool { servers.isEmpty }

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
    /// v88：当前方案，决定读哪一份域名直连名单（云盘/反诈/百度各一份）。
    private let allowlistKind: ProxyProfileKind
    private let selector: GatewaySelector?
    private let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.listener")
    private var listeners: [NWListener] = []
    private var sessions: [UUID: ProxySession] = [:]
    /// 已接受的客户端连接数，用于诊断展示。
    private var connectionCount = 0
    /// v98（评审 MAJOR）：诊断线程读计数走这里。原来直接读 `connectionCount`，
    /// 而它在 accept 里不在同一个串行队列上自增，属于跨线程读写同一变量。
    var connectionCountSnapshot: Int { queue.sync { connectionCount } }
    /// 已成功绑定的监听地址（读写统一走 queue，避免诊断线程跨队列读数组）。
    private var boundHostsStorage: [String] = []
    var boundHosts: [String] { queue.sync { boundHostsStorage } }
    /// 最近一次握手成功的网关名 / 网关 IP（v95：IP 单独记，同名网关也不会对错）。
    private var activeGatewayNameStorage = ""
    private var activeGatewayHostStorage = ""
    var activeGatewayName: String { queue.sync { activeGatewayNameStorage } }
    var activeGatewayHost: String { queue.sync { activeGatewayHostStorage } }

    /// 启动预热/诊断也能点亮「当前网关」。
    public func markActiveGateway(_ name: String, host: String = "") {
        queue.async { [weak self] in
            self?.activeGatewayNameStorage = name
            if !host.isEmpty { self?.activeGatewayHostStorage = host }
        }
    }

    public init(config: ProxyConfig, gateway: GatewayPolicy? = nil, gatewayForAll: Bool = false,
                allowlistKind: ProxyProfileKind = .pan) {
        self.config = config
        self.gateway = gateway
        self.gatewayForAll = gatewayForAll
        self.allowlistKind = allowlistKind
        self.selector = gateway.map { GatewaySelector(servers: $0.orderedServers) }
        // v84：总容量 = 每网关条数（App 内可调）× 网关数；扩展侧 2 秒内跟随新设置。
        GatewaySlot.shared.configure(hosts: max(1, gateway?.servers.count ?? 1))
    }

    /// 先绑 `127.0.0.1`：这个地址在任何时刻都存在，隧道设置下发之前就能用。
    public func start(completion: @escaping (Bool) -> Void) {
        startListener(host: TunnelConstants.listenHost, completion: completion)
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
                self?.boundHostsStorage.append(host)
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
        let per = snap.hosts > 1 ? "每网关 \(snap.perHost) 条 × \(snap.hosts)" : "每网关 \(snap.perHost) 条"
        return "并发 \(snap.count)/\(snap.capacity)\(over)（\(per)｜\(snap.detail)）"
    }

    var gatewayExitsText: String {
        queue.sync {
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
            onGatewaySuccess: { [weak self] name, host in
                self?.queue.async {
                    self?.activeGatewayNameStorage = name
                    self?.activeGatewayHostStorage = host
                    self?.gatewaySuccessCount += 1
                    self?.lastGatewayOKAt = Date()
                }
            },
            onGatewayFailure: { [weak self] in
                self?.queue.async { self?.gatewayFailureCount += 1 }
            },
            allowlistKind: allowlistKind
        )
        queue.async {
            self.connectionCount += 1
            self.sessions[session.id] = session
        }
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

/// 网关并发登记（v38 起是软限制，不是闸门）。
/// 旧版按「一次只放行一条」把这里写成单通道，那条结论来自 11-29 的误测；
/// 2026-11-30 10:00 重测：同一网关并发 1/2/4/8/16/32 条全 200，六网关并行全 200，
/// 单条下载 65 Mbps。所以现在只登记并发数、超了照样放行，绝不再因为「通道被占」回退直连。
final class GatewaySlot {
    static let shared = GatewaySlot()

    private let lock = NSLock()
    private var holders: [UUID: (label: String, since: Date)] = [:]
    private var hosts = 1
    /// v84：每网关并发上限，可在 App 里调（默认 8，范围 4–32）。
    private var perHost = GatewaySlotPreference.defaultPerHost
    /// v102v：初始应为 distantPast（缓存过期）；distantFuture 会让 refreshPreferenceLocked 首轮永远跳过。
    private var preferenceReadAt = Date.distantPast
    private var capacity = GatewaySlotPreference.defaultPerHost
    private(set) var oversubscribed = 0

    /// v84：总容量 = 每网关条数 × 网关数量。
    func configure(hosts: Int) {
        lock.lock(); defer { lock.unlock() }
        self.hosts = max(1, hosts)
        self.perHost = GatewaySlotPreference.perHost
        self.preferenceReadAt = Date().addingTimeInterval(2)
        self.capacity = max(1, self.perHost * self.hosts)
    }

    /// v84：用户改完上限，扩展侧 2 秒内跟上（调用方已持锁）。
    private func refreshPreferenceLocked() {
        let now = Date()
        guard now >= preferenceReadAt else { return }
        preferenceReadAt = now.addingTimeInterval(2)
        let value = GatewaySlotPreference.perHost
        guard value != perHost else { return }
        perHost = value
        capacity = max(1, perHost * hosts)
    }

    func snapshot() -> (count: Int, capacity: Int, perHost: Int, hosts: Int, oversubscribed: Int, detail: String) {
        lock.lock(); defer { lock.unlock() }
        refreshPreferenceLocked()
        let detail = holders.values
            .sorted { $0.since < $1.since }
            .prefix(4)
            .map { $0.label }
            .joined(separator: "、")
        return (holders.count, capacity, perHost, hosts, oversubscribed, detail.isEmpty ? "无" : detail)
    }

    /// 一律放行，只做登记与超发计数。
    @discardableResult
    func tryAcquire(_ id: UUID, label: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        refreshPreferenceLocked()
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
    private let onGatewaySuccess: (String, String) -> Void
    private let onGatewayFailure: () -> Void
    /// 代理范围=全部网页流量时，任何 CONNECT 都交给网关。
    private let gatewayForAll: Bool
    /// v88：当前方案，决定读哪一份直连名单（云盘/反诈/百度）。
    private let allowlistKind: ProxyProfileKind
    /// 回退直连的原因，写进 TRAFFIC 行，避免「全是直连却不知道为什么」。
    private var exitReason = ""
    /// 上一次网关失败的具体原因（拒绝码 / 无响应 / 超时）。
    private var lastGatewayNote = ""
    /// v81：同一次运行里同一目标只记一次 GATEWAY403。
    private var gateway403Noted = Set<String>()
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
    private var timeoutWork: DispatchWorkItem?
    /// v87：数据阶段的空闲止损。连接阶段有 `connectTimeout`，数据阶段原来完全没有超时——
    /// 日志里 ≥30 秒的 proxy 慢会话 348 条（console.bce.baidu.com 83 次/3384.9s、dumate-svc 56 次/3172.3s）
    /// 就是这类连接长期占着网关槽位，把「超发」推高。
    private var lastActivityAt = Date()
    private var idleWork: DispatchWorkItem?
    private static let idleLimit: TimeInterval = 60
    private static let idleCheckInterval: TimeInterval = 10
    private var targetDescription = ""
    private var realHost = ""
    private var realPort = 443
    /// 这条连接是什么时候进来的，用于流量日志里的耗时。
    private let startedAt = Date()
    /// 同一连接只记一条 TRAFFIC，避免网关重试导致重复。
    private var loggedTraffic = false
    /// 本会话上行 / 下行字节；关会话时写成一行 SESSION，导出后按域名归账。
    private var upBytes = 0
    private var downBytes = 0
    /// 本会话最终出口的标记形式（`网关_云盘官方` / `直连` / `改写_...`）。
    private var sessionExit = ""
    private var loggedSession = false
    /// v45：明文 HTTP 借网关隧道走（不回 200，静默转发）。
    private var silentTunnel = false
    private var silentRequestHead: Data?
    private var silentHeadBytes = 0

    /// 上游建连超时：免流 IP 在非联通网络里往往不可达，没有超时会一直挂着。
    /// v62：10 秒 → 4 秒。实测网关握手只要 40–106ms，4 秒足够；原来是 10 秒 × 连试五六个网关，
    /// QQ 的 configsvr/wspeed 这类连接被拖到 30–40 秒，表现就是「QQ 没网」。
    /// v63：按端口分档。常规网页端口 4 秒，非常规端口（CDN 的 58001/4430/32443 之类）3 秒，
    /// 因为实测网关对「目标端口没开」的 CONNECT 要 6 秒才判超时，等满 4 秒纯亏。
    /// v68：IPv6 字面量目标在这套「只接管 IPv4」的隧道里基本连不通，超时从 4 秒收到 2 秒，
    /// 省掉日志里 `2402:4e00:…:443` 那种一次 4 秒、连试 4 次的白等。
    private var connectTimeout: TimeInterval {
        GatewayHostPolicy.isIPv6Literal(realHost) ? 2 : GatewayPortPolicy.probeTimeout(port: realPort)
    }

    init(client: NWConnection,
         config: ProxyConfig,
         gateway: GatewayPolicy?,
         gatewayForAll: Bool,
         selector: GatewaySelector?,
         onClose: @escaping (UUID) -> Void,
         onGatewaySuccess: @escaping (String, String) -> Void,
         onGatewayFailure: @escaping () -> Void,
         allowlistKind: ProxyProfileKind = .pan) {
        self.client = client
        self.config = config
        self.gateway = gateway
        self.gatewayForAll = gatewayForAll
        self.allowlistKind = allowlistKind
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
        // v87：从这里开始看空闲，60 秒没有任何数据流动就断掉，让上层重试。
        scheduleIdleCheck()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        logSessionIfNeeded()
        if holdsGatewaySlot {
            GatewaySlot.shared.release(id)
            holdsGatewaySlot = false
        }
        timeoutWork?.cancel()
        timeoutWork = nil
        idleWork?.cancel()
        idleWork = nil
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

    private func passthroughDecision(host: String, port: Int, isConnect: Bool) -> RoutingDecision {
        RoutingDecision(upstreamHost: host,
                        upstreamPort: port,
                        template: config.core.https.first,
                        deletedHeaderNames: [],
                        scheme: isConnect ? .https : .http,
                        mode: .passthrough,
                        gateway: nil)
    }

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
                                        gateway: gateway,
                                        directAllowlist: DirectAllowlist.domains(for: allowlistKind))
        // v79：直连名单命中，出口标签写清楚原因（SESSION 行里看得到）。
        if decision.allowlisted { exitReason = "直连名单" }
        // v63：目标如果是 IPv6 字面量，网关百分之百过不去（`CONNECT 2408:...:443@后缀` 被 squid 403），
        // 连规则命中的也直接改成直连，省掉「5 个网关 × 4 秒」的白等。
        // 日志里 34 条 `未完成` 全是这种，占满了 QQ 空间视频/图片的 IPv6 CDN 请求。
        // v64：IP 查询服务一律直连（走网关会「未完成」，显示当前 IP 就永远查不出来）。
        // v68：两处「命中规则也要改成直连」的条件合并成一个 helper（原来同样的 8 行抄了两遍）。
        if decision.mode == .gateway,
           DirectHostPolicy.isDirectOnly(destination.host) || !GatewayHostPolicy.canUseGateway(destination.host) {
            decision = passthroughDecision(host: destination.host, port: destination.port, isConnect: isConnect)
        }
        // 全局代理模式：没命中规则的 CONNECT 也交给网关。
        // v44 去掉了「一次 503 就 2 分钟内全站直连」的全局熔断：实测同一条 CONNECT 隔几秒就 200，
        // 熔断只会把本来能免流的连接全推去计费。失败换网关重试，v62 起最多试 3 个再回退直连。
        // v62：CONNECT 也只让网页端口走网关。QQ 的 5533/5005/5010 这类 P2P/中转端口走网关没有
        // 免流意义（日志里全是 exit=未完成、耗时 10–23 秒），直接直连反而更快。
        // v63（方案一）：改成「除必须直连的端口外，所有端口先试网关」。原因：计费里 80% 的字节
        // 来自 CDN 的非常规端口（58001、4430、32443/33443、16718、17923），实测网关对这些
        // 目标端口真在监听时同样回 200，能免流。省下来的等待靠两件事兜住：
        //   · 非常规端口超时从 4 秒收到 3 秒（GatewayPortPolicy.probeTimeout）；
        //   · 失败过的 host:port 进 GatewaySkipCache，5 分钟内同目标直接直连，不再重复白等。
        // v66：修顺序 bug —— 原来 IPv6 / IP 查询域名的判断写在「全局代理注入」之前，
        // 注入出来的新决策又回到 .gateway，等于白判（日志里 api.ipify.org 依旧 exit=未完成 ms=7817）。
        // 现在把这两条直接并进注入条件。
        let gatewayPort = GatewayPortPolicy.allowsGateway(destination.port)
            && GatewayHostPolicy.canUseGateway(destination.host)
            && !DirectHostPolicy.isDirectOnly(destination.host)
            && !DirectAllowlist.matches(destination.host, for: allowlistKind)
            && !GatewaySkipCache.shared.isSkipped(host: destination.host, port: destination.port)
        if decision.mode == .passthrough, isConnect, gatewayForAll, let gateway, gatewayPort {
            decision = RoutingDecision(upstreamHost: destination.host,
                                       upstreamPort: destination.port,
                                       template: config.core.https.first,
                                       deletedHeaderNames: [],
                                       scheme: .https,
                                       mode: .gateway,
                                       gateway: gateway)
        }

        // v45：明文 HTTP（GET/POST 等，不是 CONNECT）也借网关隧道走。
        // 网关接受 `CONNECT host:80@白名单`（实测 iacc.qq.com:80、pgdt.gtimg.cn:80 全 200），
        // 隧道建好后把 origin-form 请求递进去、响应原样回给客户端——客户端以为在跟源站说话，不能回 200。
        // 这条修的是「腾讯视频广告/埋点的明文 GET 全走计费」那 1.2MB。
        // v60：8000–8999（HTTP 备用端口）也借网关隧道走——实测网关对 8080/8081 也回 200。
        // 这条把 `157.148.63.107:8080` 那类明文 GET 从计费转成走网关。
        // v63：端口条件和 CONNECT 一样放开到「除强制直连端口外全部」，判断复用 gatewayPort。
        if !isConnect, decision.mode == .passthrough, gatewayForAll, let gateway, gatewayPort {
            silentTunnel = true
            silentRequestHead = HTTPRewriter.passThrough(original: head)
            silentHeadBytes = head.byteCount
            decision = RoutingDecision(upstreamHost: destination.host,
                                       upstreamPort: destination.port,
                                       template: config.core.https.first,
                                       deletedHeaderNames: [],
                                       scheme: .https,
                                       mode: .gateway,
                                       gateway: gateway)
        }

        // v38：网关并发是软限制（实测单网关 32 条全 200），只登记不拦，不会再因为「通道被占」直连。
        if decision.mode == .gateway {
            holdsGatewaySlot = true
            GatewaySlot.shared.tryAcquire(id, label: "\(realHost):\(realPort)")
        }

        let label = isConnect ? "CONNECT" : head.method
        switch decision.mode {
        case .gateway:
            let gatewayName = decision.gateway?.name ?? ""
            ProxyLog.info("\(label) \(destination.host):\(destination.port) → 免流网关（\(gatewayName)）")
            if !silentTunnel { trimHeadFromPending(head) }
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
    /// v81：403 标记去重。
    private func noteGateway403(_ host: String) -> Bool {
        guard !gateway403Noted.contains(host) else { return false }
        if gateway403Noted.count > 512 { gateway403Noted.removeAll() }
        gateway403Noted.insert(host)
        return true
    }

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
        // v62：最多试 3 个网关。原来要把 5–6 个全走完，每次失败/超时串行叠加，
        // QQ 的登录与测速连接因此被拖到 30–40 秒（日志：configsvr 31.4s、xmaterial 36.9s、rmonitor 39.8s）。
        // v64：非常规端口只试 1 个网关（实测这类端口要么 200 要么 503，轮换只会白等 3 倍时间）；
        // 常规网页端口仍最多 3 个。
        let maxAttempts = GatewayPortPolicy.isWeb(realPort) ? min(candidates.count, 3) : 1
        guard attempt < maxAttempts else {
            let reason = lastGatewayNote.isEmpty ? "网关握手失败" : lastGatewayNote
            exitReason = reason
            if holdsGatewaySlot {
                GatewaySlot.shared.release(id)
                holdsGatewaySlot = false
            }
            // v44：不再把一次失败记成「网关不接外站」的全局标记，失败只影响这一条连接。
            // v63：非常规端口整圈都失败，说明这个目标端口给网关就是不合适（实测网关对没开的
            // 目标端口要 6 秒才超时），记进跳过表，5 分钟内同 host:port 直接直连，不再重复白等。
            // v65：跳过时长收到 90 秒。P2P/视频端口是 200/503 交替，跳过 5 分钟会让视频长时间卡在直连。
            if !GatewayPortPolicy.isWeb(realPort) {
                GatewaySkipCache.shared.skip(host: realHost, port: realPort, seconds: 90)
            }
            onGatewayFailure()
            ProxyLog.error("\(gateway.name) 的 \(candidates.count) 个网关都连不上（\(reason)），回退直连 \(self.realHost):\(self.realPort)")
            connectPassthrough(head: head)
            return
        }

        let endpoint = candidates[attempt]
        targetDescription = "\(endpoint.name) \(endpoint.host):\(endpoint.port)"
        guard (1...65535).contains(endpoint.port),
              let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else {
            startGatewayAttempt(head: head, attempt: attempt + 1)
            return
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        upstream = connection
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
        // 目标必须是真实站点（写死白名单域名会把所有站点拽到云盘 CDN，v26 的「全局没网」）。
        // v41：在真实目标后面拼「@白名单域名」，squid 只取前缀正常转发，DPI 读后缀判定免流。
        // v88：百度直连不用后缀，身份在固定请求头（Host 153.3.236.22:443 + X-T5-Auth），两者由策略决定。
        let suffix = gateway.activeSuffix
        let request = GatewayHandshake.connectRequest(host: realHost,
                                                      port: realPort,
                                                      suffix: suffix,
                                                      delHost: gateway.delHost,
                                                      identityHeaders: gateway.identityHeaders)
        ProxyLog.info("网关握手：\(endpoint.name) ← CONNECT \(realHost):\(realPort)（\(gateway.identityText)）")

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
                    self.onGatewaySuccess(endpoint.name, endpoint.host)
                    ProxyLog.info("网关 \(endpoint.name) 隧道建立成功")
                    self.logTraffic(exit: "网关 \(endpoint.name)")
                    self.finishGatewayTunnel(consumedBytes: length)
                } else {
                    let code = status.map(String.init) ?? "无法解析"
                    self.lastGatewayNote = "网关拒非白名单（\(code)）"
                    ProxyLog.error("网关 \(endpoint.name) 拒绝 CONNECT（状态 \(code)），换下一个")
                    // v63：squid 拒的域名（实测 `*.bj.bcebos.com`、`*.baidubce.com`）换哪个网关、
                    // 哪个出口都还是 403，每条连接都要把 5 个网关串一遍（日志里 bls-log 一条耗时 18 秒）。
                    // 记进跳过表：10 分钟内同 host:port 直接直连。
                    if code == "403" {
                        GatewaySkipCache.shared.skip(host: self.realHost, port: self.realPort, seconds: 120)
                        // v81：固定格式记一笔，App 侧扫日志把「网关必 403」的域名自动补进直连名单。
                        if self.noteGateway403(self.realHost) {
                            ProxyLog.info("GATEWAY403 host=\(self.realHost) port=\(self.realPort)")
                        }
                    } else if code == "503", !GatewayPortPolicy.isWeb(self.realPort) {
                        // v64：503 = squid 连不上目标（P2P 端口 200/503 交替）。同样记跳过，
                        // 免得视频分片每条都要把网关串一遍。
                        GatewaySkipCache.shared.skip(host: self.realHost, port: self.realPort, seconds: 600)
                    }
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
        // v102u：CONNECT 200 之后多出来的字节是网关侧（目标）先发来的，应该回给客户端；
        // 旧实现把 leftover 又丢回 upstream（发回给网关），方向反了。
        let gatewayLeftover = Data(gatewayInbox.dropFirst(consumedBytes))
        gatewayInbox.removeAll(keepingCapacity: false)
        var clientLeftover = pending
        pending.removeAll(keepingCapacity: false)

        // 明文 HTTP 隧道：不回 `200 Connection Established`（客户端要的是源站响应，不是代理应答），
        // 直接把 origin-form 请求头递进隧道，后面的字节照常转发。
        if silentTunnel {
            if silentHeadBytes > 0, clientLeftover.count >= silentHeadBytes {
                clientLeftover = Data(clientLeftover.dropFirst(silentHeadBytes))
            }
            let requestHead = silentRequestHead ?? Data()
            send(requestHead, to: upstream) { [weak self] in
                guard let self else { return }
                self.send(clientLeftover, to: upstream) { [weak self] in
                    guard let self else { return }
                    self.send(gatewayLeftover, to: self.client) { [weak self] in
                        self?.startRelay()
                    }
                }
            }
            return
        }

        client.send(content: HTTPRewriter.connectEstablishedResponse, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                ProxyLog.error("CONNECT 响应发送失败：\(error.localizedDescription)")
                self.close()
                return
            }
            self.send(clientLeftover, to: upstream) { [weak self] in
                guard let self else { return }
                self.send(gatewayLeftover, to: self.client) { [weak self] in
                    self?.startRelay()
                }
            }
        })
    }

    /// 发送一段隧道数据，成功后再执行下一步；发送失败按会话失败关闭。
    private func send(_ data: Data, to target: NWConnection, completion: @escaping () -> Void) {
        guard !isClosed else { return }
        guard !data.isEmpty else {
            completion()
            return
        }
        target.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                ProxyLog.error("隧道数据发送失败：\(error.localizedDescription)")
                self.close()
                return
            }
            completion()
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

    /// 出口文字转成不含空格的标记：导出后按空格分词、按前缀判断「是否走了网关」。
    static func exitToken(_ text: String) -> String {
        text
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "（", with: ":")
            .replacingOccurrences(of: "）", with: "")
    }

    /// 会话结束时写一行 SESSION：域名、端口、出口、上下行字节、耗时。
    /// 这是「哪些站点没免流」的唯一一手依据——导出时按 host 汇总这几行。
    /// v87：空闲止损看门狗。每 10 秒看一眼，60 秒没有任何数据就关掉这条连接并记因。
    /// 只断「挂着不动」的连接：正在传数据的隧道（视频、下载）每次收包都会刷新计时，不会被误伤。
    private func scheduleIdleCheck() {
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed else { return }
            let idle = Date().timeIntervalSince(self.lastActivityAt)
            if idle >= Self.idleLimit {
                self.sessionExit = "空闲超时"
                let target = self.targetDescription.isEmpty ? "-" : self.targetDescription
                ProxyLog.info("IDLE 关闭空闲连接 \(target)（\(Int(idle)) 秒无数据）")
                self.close()
                return
            }
            self.scheduleIdleCheck()
        }
        idleWork = work
        queue.asyncAfter(deadline: .now() + Self.idleCheckInterval, execute: work)
    }

    private func logSessionIfNeeded() {
        guard !loggedSession else { return }
        loggedSession = true
        guard !realHost.isEmpty || upBytes + downBytes > 0 else { return }
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        let exit = sessionExit.isEmpty ? (holdsGatewaySlot ? "网关" : "未完成") : sessionExit
        let host = realHost.isEmpty ? "-" : realHost
        ProxyLog.info("SESSION host=\(host) port=\(realPort) exit=\(exit) up=\(upBytes) down=\(downBytes) ms=\(ms) lane=proxy")
    }

    private func cancelUpstream() {
        timeoutWork?.cancel()
        timeoutWork = nil
        upstream?.cancel()
        upstream = nil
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

    /// v68：直连参数集中一处。原本想在协议栈层钉 IPv4（治 `api.ipify.org` 那种 AAAA 先试的 4 秒超时），
    /// 但 `NWProtocolIP.Options` 这套 SDK 没有可用公开初始化器，CI 直接编译不过，故退回普通 TCP 参数。
    private func directParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    private func connectDirect(decision: RoutingDecision, head: HTTPRequestHead, isConnect: Bool) {
        guard (1...65535).contains(decision.upstreamPort),
              let port = NWEndpoint.Port(rawValue: UInt16(decision.upstreamPort)) else {
            close()
            return
        }

        targetDescription = decision.authority
        let connection = NWConnection(host: NWEndpoint.Host(decision.upstreamHost),
                                      port: port,
                                      using: directParameters())
        upstream = connection
        armTimeout(onTimeout: { [weak self] in
            guard let self, !self.isClosed else { return }
            ProxyLog.error("上游 \(self.targetDescription) 连接超时（\(Int(self.connectTimeout)) 秒）")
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

        let exitText: String = {
            switch decision.mode {
            case .gateway: return "网关 \(decision.gateway?.name ?? "-")"
            case .rewrite: return "改写 \(decision.authority)"
            case .passthrough: return exitReason.isEmpty ? "直连" : "直连（\(exitReason)）"
            }
        }()
        sessionExit = Self.exitToken(exitText)
        logTraffic(exit: exitText)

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
        queue.asyncAfter(deadline: .now() + connectTimeout, execute: work)
    }

    private func disarmTimeout() {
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
                self.lastActivityAt = Date()   // v87：有数据就刷新空闲计时
                // 双向都在这条 relay 上，按这条会话有没有占着网关分账。
                if source === self.client {
                    self.upBytes += data.count
                } else {
                    self.downBytes += data.count
                }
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
