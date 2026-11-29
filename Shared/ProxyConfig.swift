import Foundation

/// 与 Android 侧 `assets/svpn.json` 完全同构的配置模型。
///
/// 字段名、层级、默认值均与该 JSON 一一对应，因此可以直接把 Android 包里的
/// `svpn.json` 拷贝过来使用，不需要做字段改名或结构转换。
public struct ProxyConfig: Codable, Equatable {

    public struct API: Codable, Equatable {
        public var use: Bool
        public var time: Int
        public var value: String
        public var url: String

        public init(use: Bool, time: Int, value: String, url: String) {
            self.use = use
            self.time = time
            self.value = value
            self.url = url
        }
    }

    public struct DNSSetting: Codable, Equatable {
        /// Android 侧用字符串存放 DNS 序号，这里保持字符串以兼容原配置。
        public var id: String
        public var server: String

        public init(id: String, server: String) {
            self.id = id
            self.server = server
        }
    }

    public struct HTTPRule: Codable, Equatable {
        /// 为空表示直连原始目标域名；非空表示把流量改投到该 IP。
        public var ip: String
        public var port: Int
        /// Android 侧的连接串（当前配置未使用），保留是为了不丢字段。
        public var connect: String
        /// 逗号分隔的待删除请求头，匹配时不区分大小写。
        public var del: String
        /// 改写模板，支持 [M] [H] [U] [V] 占位符，可携带注入的请求头。
        public var first: String

        public init(ip: String, port: Int, connect: String, del: String, first: String) {
            self.ip = ip
            self.port = port
            self.connect = connect
            self.del = del
            self.first = first
        }

        public var deletedHeaderNames: Set<String> {
            ProxyConfig.headerNames(from: del)
        }
    }

    public struct HTTPSRule: Codable, Equatable {
        public var ip: String
        public var port: Int
        /// false 表示不再按原始目标转发，一律改投 `ip`。
        public var forward: Bool
        public var del: String
        public var first: String

        public init(ip: String, port: Int, forward: Bool, del: String, first: String) {
            self.ip = ip
            self.port = port
            self.forward = forward
            self.del = del
            self.first = first
        }

        public var deletedHeaderNames: Set<String> {
            ProxyConfig.headerNames(from: del)
        }
    }

    public struct Core: Codable, Equatable {
        public var dns: DNSSetting
        public var http: HTTPRule
        public var https: HTTPSRule

        public init(dns: DNSSetting, http: HTTPRule, https: HTTPSRule) {
            self.dns = dns
            self.http = http
            self.https = https
        }
    }

    public var name: String
    public var note: String
    public var api: API
    public var core: Core

    public init(name: String, note: String, api: API, core: Core) {
        self.name = name
        self.note = note
        self.api = api
        self.core = core
    }
}

public extension ProxyConfig {

    /// Android 包 `assets/svpn.json` 的原样内容，作为找不到外部配置时的兜底。
    static let fallback = ProxyConfig(
        name: "联通云盘直连",
        note: "联通云盘直连",
        api: API(use: false, time: 0, value: "", url: ""),
        core: Core(
            dns: DNSSetting(id: "0", server: "119.29.29.29"),
            http: HTTPRule(
                ip: "",
                port: 443,
                connect: "",
                del: "Host,X-Online-Host,X-T5-Auth",
                first: "[M] http://[H][U] [V]\r\nHost: 153.3.236.22\r\nX-T5-Auth: 683556433\r\n"
            ),
            https: HTTPSRule(
                ip: "220.181.7.1",
                port: 443,
                forward: false,
                del: "Host,X-Online-Host",
                first: "[M] [H]@hydownload.pan.wo.cn [V]\r\n"
            )
        )
    )

    /// 把逗号分隔的请求头名拆成集合，忽略空白与空项。
    static func headerNames(from list: String) -> Set<String> {
        let names = list
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Set(names)
    }

    /// 从改写模板里取出被固定写入的白名单域名，例如 `[M] [H]@hydownload.pan.wo.cn [V]`
    /// 中的 `hydownload.pan.wo.cn`。取不到时返回 nil。
    static func whitelistHost(inTemplate template: String) -> String? {
        guard let atIndex = template.firstIndex(of: "@") else { return nil }
        let tail = template[template.index(after: atIndex)...]
        let host = tail.split(whereSeparator: { $0 == " " || $0 == "\r" || $0 == "\n" || $0 == "/" }).first
        guard let value = host.map(String.init), !value.isEmpty else { return nil }
        return value
    }

    /// 配置自检：DNS 必须可解析、端口必须在合法区间、模板必须带请求行。
    func validationIssues() -> [String] {
        var issues: [String] = []
        if core.dns.server.isEmpty || !Self.isValidIPv4(core.dns.server) {
            issues.append("DNS 服务器缺失或不是合法 IPv4：\(core.dns.server)")
        }
        if !(1...65535).contains(core.http.port) {
            issues.append("HTTP 规则端口越界：\(core.http.port)")
        }
        if !(1...65535).contains(core.https.port) {
            issues.append("HTTPS 规则端口越界：\(core.https.port)")
        }
        if !core.http.ip.isEmpty && !Self.isValidIPv4(core.http.ip) {
            issues.append("HTTP 规则 IP 不是合法 IPv4：\(core.http.ip)")
        }
        if !core.https.ip.isEmpty && !Self.isValidIPv4(core.https.ip) {
            issues.append("HTTPS 规则 IP 不是合法 IPv4：\(core.https.ip)")
        }
        if core.http.first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("HTTP 改写模板为空")
        }
        if core.https.first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("HTTPS 改写模板为空")
        }
        return issues
    }

    static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let number = Int(part), String(number) == part else { return false }
            return (0...255).contains(number)
        }
    }
}