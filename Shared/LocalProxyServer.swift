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

/// 本地 HTTP/HTTPS 代理。系统侧通过隧道配置的 `proxySettings` 把请求交给它，
/// 由它按规则改写后再发往真正的目标。
public final class LocalProxyServer {

    private let config: ProxyConfig
    private let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.listener")
    private var listener: NWListener?
    private var sessions: [UUID: ProxySession] = [:]
    /// 已接受的客户端连接数，仅用于诊断展示。
    public private(set) var connectionCount = 0

    public init(config: ProxyConfig) {
        self.config = config
    }

    public func start() throws {
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: TunnelConstants.listenPort) else {
            throw ProxyServerError.invalidPort
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(TunnelConstants.listenHost),
            port: port
        )

        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ProxyLog.info("本地代理已监听 \(TunnelConstants.listenHost):\(TunnelConstants.listenPort)")
            case .failed(let error):
                ProxyLog.error("本地代理监听失败：\(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        queue.sync {
            for session in sessions.values {
                session.close()
            }
            sessions.removeAll()
        }
        ProxyLog.info("本地代理已停止")
    }

    private func accept(_ connection: NWConnection) {
        let session = ProxySession(client: connection, config: config) { [weak self] id in
            self?.queue.async { self?.sessions.removeValue(forKey: id) }
        }
        connectionCount += 1
        queue.async { self.sessions[session.id] = session }
        session.start()
    }
}

/// 单条客户端连接：读头 → 定位规则 → 建上游连接 → 改写/透传。
final class ProxySession {

    let id = UUID()

    private let client: NWConnection
    private let config: ProxyConfig
    private let onClose: (UUID) -> Void
    private let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.session")

    private var upstream: NWConnection?
    private var pending = Data()
    private var isClosed = false

    init(client: NWConnection, config: ProxyConfig, onClose: @escaping (UUID) -> Void) {
        self.client = client
        self.config = config
        self.onClose = onClose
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
        if head.method.uppercased() == "CONNECT" {
            let target = TemplateExpander.splitAuthority(head.target, defaultPort: 443)
            let decision = RuleEngine.decide(host: target.host, port: target.port, isConnect: true, config: config)
            ProxyLog.info("CONNECT \(head.target) → \(decision.authority)")
            connectUpstream(decision: decision, head: head, rewrite: false)
            return
        }

        let destination: (host: String, port: Int)
        if let absolute = RuleEngine.parseAbsoluteForm(head.target, defaultPort: 80) {
            destination = absolute
        } else {
            let hostHeader = head.headers.first { $0.name.caseInsensitiveCompare("Host") == .orderedSame }?.value ?? ""
            destination = TemplateExpander.splitAuthority(hostHeader, defaultPort: 80)
        }

        let decision = RuleEngine.decide(host: destination.host, port: destination.port, isConnect: false, config: config)
        ProxyLog.info("\(head.method) \(head.target) → \(decision.authority)")
        connectUpstream(decision: decision, head: head, rewrite: true)
    }

    // MARK: - 上游连接

    private func connectUpstream(decision: RoutingDecision, head: HTTPRequestHead, rewrite: Bool) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: decision.upstreamPort)) else {
            close()
            return
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(decision.upstreamHost), port: port, using: parameters)
        upstream = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.handleUpstreamReady(decision: decision, head: head, rewrite: rewrite)
            case .failed(let error):
                ProxyLog.error("上游连接失败：\(error.localizedDescription)")
                self.close()
            case .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func handleUpstreamReady(decision: RoutingDecision, head: HTTPRequestHead, rewrite: Bool) {
        guard let upstream else { return }

        let leftover = pending.dropFirst(head.byteCount)
        pending.removeAll(keepingCapacity: false)

        if rewrite {
            let rewritten = HTTPRewriter.rewrite(
                original: head,
                template: decision.template,
                authority: decision.authority,
                deletedHeaderNames: decision.deletedHeaderNames
            )
            upstream.send(content: rewritten, completion: .contentProcessed { [weak self] error in
                if let error {
                    ProxyLog.error("改写请求发送失败：\(error.localizedDescription)")
                    self?.close()
                    return
                }
                self?.sendLeftover(Data(leftover), to: upstream)
            })
        } else {
            client.send(content: HTTPRewriter.connectEstablishedResponse, completion: .contentProcessed { [weak self] error in
                if let error {
                    ProxyLog.error("CONNECT 响应发送失败：\(error.localizedDescription)")
                    self?.close()
                    return
                }
                self?.sendLeftover(Data(leftover), to: upstream)
            })
        }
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

    // MARK: - 双向透传

    private func startRelay() {
        guard let upstream else { return }
        relay(from: client, to: upstream)
        relay(from: upstream, to: client)
    }

    private func relay(from source: NWConnection, to target: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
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