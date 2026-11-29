import Foundation

public enum ProxyScheme: String {
    case http
    case https
}

/// 一条连接在规则表里命中后的完整处理结果。
public struct RoutingDecision {
    /// 实际要连的对端地址：规则里 `ip` 非空且命中时就是它，否则保持原始域名。
    public let upstreamHost: String
    public let upstreamPort: Int
    /// 明文请求使用的改写模板（原样取自配置）。
    public let template: String
    /// 需要从原始请求里删掉的请求头（小写化前的原始写法保留在配置里）。
    public let deletedHeaderNames: Set<String>
    public let scheme: ProxyScheme
    /// true 表示没命中免流规则：按原始目标直连，不做任何改写。
    ///
    /// v5 起引入。v4 之前「所有 CONNECT 一律改投 `core.https.ip`」的写法只有在
    /// 代理只处理白名单域名时才安全；一旦代理范围放开到全部流量，任意 HTTPS 都会被
    /// 劫持到免流 IP 上，表现就是「开了隧道全网没网」。
    public let isPassThrough: Bool

    /// 展开模板时替换 `[H]` 用的 authority，始终带端口，语义与 Android 侧一致。
    public var authority: String {
        "\(upstreamHost):\(upstreamPort)"
    }

    public init(upstreamHost: String,
                upstreamPort: Int,
                template: String,
                deletedHeaderNames: Set<String>,
                scheme: ProxyScheme,
                isPassThrough: Bool) {
        self.upstreamHost = upstreamHost
        self.upstreamPort = upstreamPort
        self.template = template
        self.deletedHeaderNames = deletedHeaderNames
        self.scheme = scheme
        self.isPassThrough = isPassThrough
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
    public static func decide(host: String,
                              port: Int,
                              isConnect: Bool,
                              config: ProxyConfig) -> RoutingDecision {
        let httpsRule = config.core.https
        let httpRule = config.core.http
        let matched = config.matches(host: host)

        // 443、CONNECT、以及模板点名的主机都归 HTTPS 规则管；命中且规则给了 IP 才改写。
        let whitelistHost = ProxyConfig.whitelistHost(inTemplate: httpsRule.first)
        let isWhitelistHost = whitelistHost.map { host.caseInsensitiveCompare($0) == .orderedSame } ?? false
        if isConnect || port == httpsRule.port || (isWhitelistHost && !httpsRule.ip.isEmpty) {
            if matched, !httpsRule.ip.isEmpty {
                return RoutingDecision(upstreamHost: httpsRule.ip,
                                       upstreamPort: httpsRule.port,
                                       template: httpsRule.first,
                                       deletedHeaderNames: httpsRule.deletedHeaderNames,
                                       scheme: .https,
                                       isPassThrough: false)
            }
            return RoutingDecision(upstreamHost: host,
                                   upstreamPort: port > 0 ? port : httpsRule.port,
                                   template: httpsRule.first,
                                   deletedHeaderNames: [],
                                   scheme: .https,
                                   isPassThrough: true)
        }

        if matched, !httpRule.ip.isEmpty {
            return RoutingDecision(upstreamHost: httpRule.ip,
                                   upstreamPort: httpRule.port,
                                   template: httpRule.first,
                                   deletedHeaderNames: httpRule.deletedHeaderNames,
                                   scheme: .http,
                                   isPassThrough: false)
        }
        return RoutingDecision(upstreamHost: host,
                               upstreamPort: port > 0 ? port : 80,
                               template: httpRule.first,
                               deletedHeaderNames: [],
                               scheme: .http,
                               isPassThrough: true)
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
    public static func summaryLines(config: ProxyConfig) -> [String] {
        let httpsRule = config.core.https
        let httpRule = config.core.http
        var lines: [String] = []
        lines.append("DNS：\(config.core.dns.server)")
        let hosts = config.matchHosts
        lines.append("改写域名：\(hosts.isEmpty ? "未配置（全部直连）" : hosts.joined(separator: "、"))")
        let httpTarget = httpRule.ip.isEmpty ? "原始域名" : httpRule.ip
        lines.append("HTTP → \(httpTarget):\(httpRule.port)，删除 \(httpRule.del.isEmpty ? "无" : httpRule.del)")
        let httpsTarget = httpsRule.ip.isEmpty ? "原始域名" : httpsRule.ip
        var httpsLine = "HTTPS → \(httpsTarget):\(httpsRule.port)"
        if let whitelist = ProxyConfig.whitelistHost(inTemplate: httpsRule.first) {
            httpsLine += "，白名单 \(whitelist)"
        }
        lines.append(httpsLine)
        return lines
    }
}
