import Foundation

public enum ProxyScheme: String {
    case http
    case https
}

/// 一条连接该怎么走。
public enum RoutingMode: String {
    /// 没命中规则：按原始目标直连。
    case passthrough
    /// 命中 `svpn.json` 的改写规则：按模板改头后直连规则里的对端。
    case rewrite
    /// 命中免流网关：先连网关，用 `CONNECT <免流主机>` 建立隧道。
    case gateway
}

/// 一条连接在规则表里命中后的完整处理结果。
public struct RoutingDecision {
    /// 实际要连的对端地址：改写时是规则里的 IP，网关模式是原始域名。
    public let upstreamHost: String
    public let upstreamPort: Int
    /// 明文请求使用的改写模板（原样取自配置）。
    public let template: String
    /// 需要从原始请求里删掉的请求头（小写化前的原始写法保留在配置里）。
    public let deletedHeaderNames: Set<String>
    public let scheme: ProxyScheme
    public let mode: RoutingMode
    /// 命中免流网关时带出来的网关策略；其余模式为 nil。
    public let gateway: GatewayPolicy?
    /// v79：命中了用户的「域名直连名单」，一律直连（不试网关、不改写）。
    public let allowlisted: Bool

    /// 兼容 v5 语义：没命中规则时为 true。
    public var isPassThrough: Bool { mode == .passthrough }

    /// 展开模板时替换 `[H]` 用的 authority，始终带端口，语义与 Android 侧一致。
    public var authority: String {
        "\(upstreamHost):\(upstreamPort)"
    }

    public init(upstreamHost: String,
                upstreamPort: Int,
                template: String,
                deletedHeaderNames: Set<String>,
                scheme: ProxyScheme,
                mode: RoutingMode,
                gateway: GatewayPolicy? = nil,
                allowlisted: Bool = false) {
        self.upstreamHost = upstreamHost
        self.upstreamPort = upstreamPort
        self.template = template
        self.deletedHeaderNames = deletedHeaderNames
        self.scheme = scheme
        self.mode = mode
        self.gateway = gateway
        self.allowlisted = allowlisted
    }
}

/// 规则匹配引擎，逻辑与 `svpn.json` 的三段配置一一对应：
/// - `core.dns.server` 作为隧道 DNS；
/// - `core.http.*` 处理明文 HTTP 请求，注入模板里的 Host / X-T5-Auth 并删除指定头；
/// - `core.https.*` 处理 443 端口（含 CONNECT 隧道）的流量，把对端改投到固定 IP，
///   模板里 `[H]@白名单域名` 的写法用于让报文里的目标域名保持为白名单域名。
///
/// 匹配边界（v5）：只有配置里点名的主机（`ProxyConfig.matchHosts`）才会被改写，
/// 其余主机一律直连透传。这样代理范围即使放开到全部流量，也不会把无关流量
/// 打到免流 IP 上——那是上一版「开隧道就断网」的直接原因。
public enum RuleEngine {

    /// - Parameters:
    ///   - host: 客户端请求的目标域名（CONNECT 或绝对 URL 中解析得到）。
    ///   - port: 客户端请求的目标端口。
    ///   - isConnect: 是否为 CONNECT 隧道（TLS 透传）。
    ///   - gateway: 免流网关策略。给了它且命中域名时优先走网关，
    ///     没给就退回 `svpn.json` 的「改头直连规则 IP」写法。
    public static func decide(host: String,
                              port: Int,
                              isConnect: Bool,
                              config: ProxyConfig,
                              gateway: GatewayPolicy? = nil,
                              directAllowlist: [String] = []) -> RoutingDecision {
        let httpsRule = config.core.https
        let httpRule = config.core.http
        let matched = config.matches(host: host)

        // v79：直连名单优先于一切——名单里的域名既不试网关，也不做改写，按原目标直连。
        if DirectAllowlist.matches(host, in: directAllowlist) {
            let isHTTPSPort = isConnect || port == httpsRule.port
            return RoutingDecision(upstreamHost: host,
                                   upstreamPort: port > 0 ? port : (isHTTPSPort ? httpsRule.port : 80),
                                   template: isHTTPSPort ? httpsRule.first : httpRule.first,
                                   deletedHeaderNames: [],
                                   scheme: isHTTPSPort ? .https : .http,
                                   mode: .passthrough,
                                   gateway: nil,
                                   allowlisted: true)
        }

        let whitelistHost = ProxyConfig.whitelistHost(inTemplate: httpsRule.first)
        let isWhitelistHost = whitelistHost.map { host.caseInsensitiveCompare($0) == .orderedSame } ?? false
        let isHTTPS = isConnect || port == httpsRule.port || (isWhitelistHost && !httpsRule.ip.isEmpty)

        if isHTTPS {
            let targetPort = port > 0 ? port : httpsRule.port

            if matched, let gateway, isConnect {
                return RoutingDecision(upstreamHost: host,
                                       upstreamPort: targetPort,
                                       template: httpsRule.first,
                                       deletedHeaderNames: httpsRule.deletedHeaderNames,
                                       scheme: .https,
                                       mode: .gateway,
                                       gateway: gateway)
            }
            if matched, !httpsRule.ip.isEmpty {
                return RoutingDecision(upstreamHost: httpsRule.ip,
                                       upstreamPort: httpsRule.port,
                                       template: httpsRule.first,
                                       deletedHeaderNames: httpsRule.deletedHeaderNames,
                                       scheme: .https,
                                       mode: .rewrite)
            }
            return RoutingDecision(upstreamHost: host,
                                   upstreamPort: targetPort,
                                   template: httpsRule.first,
                                   deletedHeaderNames: [],
                                   scheme: .https,
                                   mode: .passthrough)
        }

        if matched, !httpRule.ip.isEmpty {
            return RoutingDecision(upstreamHost: httpRule.ip,
                                   upstreamPort: httpRule.port,
                                   template: httpRule.first,
                                   deletedHeaderNames: httpRule.deletedHeaderNames,
                                   scheme: .http,
                                   mode: .rewrite)
        }
        return RoutingDecision(upstreamHost: host,
                               upstreamPort: port > 0 ? port : 80,
                               template: httpRule.first,
                               deletedHeaderNames: [],
                               scheme: .http,
                               mode: .passthrough)
    }

    /// 解析绝对形式请求目标 `http://[user@]host[:port]/path`。
    public static func parseAbsoluteForm(_ target: String, defaultPort: Int = 80) -> (host: String, port: Int)? {
        guard let schemeRange = target.range(of: "://") else { return nil }
        let rest = target[schemeRange.upperBound...]
        let authorityPart = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        var authority = String(authorityPart)
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        guard !authority.isEmpty else { return nil }
        let parts = TemplateExpander.splitAuthority(authority, defaultPort: defaultPort)
        return (parts.host, parts.port)
    }

    /// App 首页展示用的规则摘要。
    ///
    /// v88：加了 `gateway` 之后摘要能体现「当前是哪个方案、免流身份是什么、几个出口」——
    /// 原来三套配置的摘要都只有 4 行且前缀相同，切方案时看着像「没变化」。
    public static func summaryLines(config: ProxyConfig, gateway: GatewayPolicy? = nil) -> [String] {
        let httpsRule = config.core.https
        let httpRule = config.core.http
        var lines: [String] = []
        if let gateway {
            lines.append("方案：\(gateway.name) · \(gateway.servers.count) 个网关")
            lines.append("免流身份：\(gateway.identityText)")
        }
        lines.append("DNS：\(config.core.dns.server)")
        let hosts = config.matchHosts
        lines.append("改写域名：\(hosts.isEmpty ? "未配置（全部直连）" : hosts.joined(separator: "、"))")
        let httpTarget = httpRule.ip.isEmpty ? "原始域名" : httpRule.ip
        lines.append("HTTP → \(httpTarget):\(httpRule.port)，删除 \(httpRule.del.isEmpty ? "无" : httpRule.del)")
        let httpsTarget = httpsRule.ip.isEmpty ? "原始域名" : httpsRule.ip
        var httpsLine = "HTTPS → \(httpsTarget):\(httpsRule.port)"
        if let whitelist = ProxyConfig.whitelistHost(inTemplate: httpsRule.first) {
            httpsLine += "，白名单 \(whitelist)"
        } else if httpsRule.first.contains("X-T5-Auth") {
            httpsLine += "，免流身份走 X-T5-Auth 请求头"
        }
        lines.append(httpsLine)
        return lines
    }
}
