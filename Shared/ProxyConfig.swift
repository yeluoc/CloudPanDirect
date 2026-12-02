import Foundation

/// 主 App 与网络扩展共用的常量。
public enum TunnelConstants {
    /// 网络扩展的 Bundle Identifier，必须与工程里的 Extension target 一致。
    public static let providerBundleIdentifier = "app.sapodilla5177.pomegranate3482.tunnel"
    /// 本地代理监听地址与端口，扩展与 App 两侧都从这里取值。
    /// 127.0.0.1 任何时刻都存在，隧道设置下发之前就能绑定。
    public static let listenHost = "127.0.0.1"
    /// 隧道自身的虚拟地址：隧道设置生效后才存在，作为代理地址的备选（也是首选）。
    public static let tunnelAddress = "198.18.0.1"
    public static let listenPort: UInt16 = 7078
    /// 配置文件名，沿用 Android 侧的命名，方便直接复制原文件。
    public static let configFileName = "svpn.json"
    /// 通过 providerConfiguration 传给扩展的键。
    public static let providerConfigKey = "configFileName"
    /// 代理范围（v5）："matched" 只代理规则域名，"all" 代理全部网页流量。
    public static let proxyScopeKey = "proxyScope"
    /// v4 的旧键：是否接管默认路由。仅作向后兼容读取，v5 起永不接管路由。
    public static let fullTunnelKey = "fullTunnel"
    /// 是否接管默认路由。与「代理范围」解耦：关掉后其它 App（离线下载、游戏、语音）完全正常，
    /// 代价是系统代理不生效——网页也不再走本地代理。
    public static let routingKey = "takeOverRoute"
    /// 是否使用免流网关（云盘直连）。默认开，关掉就走 `svpn.json` 的改头直连写法。
    public static let gatewayEnabledKey = "gatewayEnabled"
    /// 网关策略的覆盖文件名（App Group 内）。
    public static let gatewayFileName = "cloudpan-direct.json"
    /// 代理地址走法："loopback"（127.0.0.1，默认）或 "tunnel"（198.18.0.1 + 把它的 /32 纳入隧道）。
    public static let proxyAddressModeKey = "proxyAddressMode"
    /// v80：配置 JSON 全文。App 建隧道时一起塞进 providerConfiguration，
    /// 巨魔（TrollStore）伪签名拿不到 App Group 时，扩展靠它把配置带进来。
    public static let configTextKey = "configText"
    /// v84：每条网关的并发上限（App Group UserDefaults）。总容量 = 该值 × 网关数，扩展侧 2 秒刷新。
    public static let gatewaySlotsKey = "gateway.slotsPerHost"
}

/// v84：每条网关的并发上限。总容量 = 该值 × 网关数；改完扩展侧 2 秒内跟随，不用重连隧道。
/// 依据：诊断里「并发 44/40，超发 34 次」——上限打满后多出来的连接只能排队等槽位，握手延迟会叠加。
public enum GatewaySlotPreference {
    public static let minimum = 4
    public static let maximum = 32
    public static let defaultPerHost = 8

    public static var perHost: Int {
        get {
            let value = UserDefaults(suiteName: AppGroup.identifier)?.integer(forKey: TunnelConstants.gatewaySlotsKey) ?? 0
            guard value > 0 else { return defaultPerHost }
            return min(maximum, max(minimum, value))
        }
        set {
            let clamped = min(maximum, max(minimum, newValue))
            UserDefaults(suiteName: AppGroup.identifier)?.set(clamped, forKey: TunnelConstants.gatewaySlotsKey)
        }
    }
}

/// 代理范围，决定系统代理作用到哪些请求上。
public enum ProxyScope: String, CaseIterable {
    /// 只代理 `svpn.json` 规则点名的主机（默认，最不影响其它 App）。
    case matched
    /// 所有 HTTP/HTTPS 都交给本地代理：命中规则改写，未命中直连透传。
    case all

    public var displayName: String {
        switch self {
        case .matched: return "仅规则域名"
        case .all: return "全部网页流量"
        }
    }

    /// 兼容 v4 的布尔语义：true = 全部，false = 仅规则域名。
    public static func decode(_ raw: Any?) -> ProxyScope? {
        if let text = raw as? String, let value = ProxyScope(rawValue: text) {
            return value
        }
        if let flag = raw as? Bool {
            return flag ? .all : .matched
        }
        return nil
    }
}

/// 一条免流网关（HTTP 代理形式）：TCP 连到网关，用 `CONNECT <免流主机>:443` 建立隧道。
/// 这是 Mihomo X（v1.9.82）`data/proxies/云盘直连.yaml` 里的写法：
/// `type: http` + `path: "@hydownload.pan.wo.cn"` + `del_host: true`。
public struct GatewayEndpoint: Codable, Equatable {
    public var name: String
    public var host: String
    public var port: Int

    public init(name: String, host: String, port: Int = 443) {
        self.name = name
        self.host = host
        self.port = port
    }
}

/// 一组免流网关 + 对外伪装的主机名。
public struct GatewayPolicy: Codable, Equatable {
    public var name: String
    public var note: String
    /// 免流域名（白名单域名）。v41 起它不再当 CONNECT 的目标，而是拼在目标后面的 `@` 后缀，
    /// 供运营商 DPI 识别；`CONNECT 真实域名:端口@pathHost`。
    public var pathHost: String
    /// `@` 后缀可轮换的备用白名单域名；为空时只用 `pathHost`。
    /// 实测 `hydownload.pan.wo.cn` 与 `h5.pan.wo.cn` 都能通过，且不影响真实转发目标。
    public var suffixHosts: [String]?
    /// true 表示不发送默认的 `Host:` 头（对应 `del_host: true`）。
    public var delHost: Bool
    /// v88：不用 `@` 后缀的方案（百度直连）靠固定请求头携带免流身份，例如
    /// `Host: 153.3.236.22:443` + `X-T5-Auth: 683556433`（对应 Mihomo 配置里的 `headers:`）。
    /// 每行原样写进 CONNECT 握手；为空则维持 `@后缀` 那一套。
    public var identityHeaders: [String]?
    public var servers: [GatewayEndpoint]
    /// v52：用户在 App 里手动点「用这个」指定的优先网关（存 host）。为空就按上次成功的顺序。
    public var preferredHost: String?

    public init(name: String, note: String, pathHost: String, delHost: Bool,
                identityHeaders: [String]? = nil,
                suffixHosts: [String]? = nil, servers: [GatewayEndpoint],
                preferredHost: String? = nil) {
        self.name = name
        self.note = note
        self.pathHost = pathHost
        self.delHost = delHost
        self.identityHeaders = identityHeaders
        self.suffixHosts = suffixHosts
        self.servers = servers
        self.preferredHost = preferredHost
    }

    /// 握手日志里的身份描述：有固定头就写第一行头，否则写 `@后缀`。
    public var identityText: String {
        if let first = identityHeaders?.first, !first.isEmpty { return first }
        let suffix = activeSuffix
        return suffix.isEmpty ? "无免流标识" : "@" + suffix
    }

    /// 把「手动指定的优先网关」提到最前，其余保持原顺序。代理路径与用户态栈都用它。
    public var orderedServers: [GatewayEndpoint] {
        guard let preferredHost, !preferredHost.isEmpty,
              let index = servers.firstIndex(where: { $0.host == preferredHost }) else {
            return servers
        }
        var list = servers
        let endpoint = list.remove(at: index)
        list.insert(endpoint, at: 0)
        return list
    }

    /// 当前要拼在 CONNECT 后面的白名单后缀（轮换用）。
    public var activeSuffix: String {
        let list = (suffixHosts ?? []).filter { !$0.isEmpty }
        guard !list.isEmpty else { return pathHost }
        let index = Int(Date().timeIntervalSince1970) % list.count
        return list[index]
    }

    /// 取自 Mihomo X v1.9.82 `data/proxies/云盘直连.yaml`（联通云盘免流）。
    public static let cloudPanDirect = GatewayPolicy(
        name: "云盘直连",
        note: "云盘官方 220.181.7.1 + Mihomo 五个备选",
        pathHost: "hydownload.pan.wo.cn",
        delHost: true,
        servers: [
            // v42：APK 原版 svpn.json 的 https 出口就是 220.181.7.1:443（`"ip":"220.181.7.1","port":443`），
            // 放在首位优先使用；其余五个来自 Mihomo 配置，作为备选与轮换。
            GatewayEndpoint(name: "云盘官方", host: "220.181.7.1"),
            GatewayEndpoint(name: "保定联通A", host: "110.242.70.68"),
            GatewayEndpoint(name: "保定联通B", host: "110.242.70.69"),
            GatewayEndpoint(name: "南京联通A", host: "153.3.237.117"),
            GatewayEndpoint(name: "苏州联通A", host: "157.0.146.158"),
            GatewayEndpoint(name: "北京联通D", host: "39.156.69.198")
        ]
    )

    /// 反诈直连：网关 IP 与云盘那套一模一样（Mihomo X v1.9.82 原样），
    /// 差别只在 `@` 后面的白名单后缀，所以按后缀现造，App 里可以把后缀改成自己的。
    public static func fraudDirect(suffix: String, name: String) -> GatewayPolicy {
        GatewayPolicy(name: name,
                      note: "反诈直连 · 后缀 \(suffix)",
                      pathHost: suffix,
                      delHost: true,
                      servers: fraudGateways)
    }

    public static let fraudDirectA = fraudDirect(suffix: ProxyProfile.defaultSuffixA, name: "反诈直连A")
    public static let fraudDirectB = fraudDirect(suffix: ProxyProfile.defaultSuffixB, name: "反诈直连B")

    /// 反诈直连（A/B 共用）的五个联通网关，与云盘直连同 IP、同 443 端口。
    public static let fraudGateways: [GatewayEndpoint] = [
        GatewayEndpoint(name: "保定联通A", host: "110.242.70.68"),
        GatewayEndpoint(name: "保定联通B", host: "110.242.70.69"),
        GatewayEndpoint(name: "南京联通A", host: "153.3.237.117"),
        GatewayEndpoint(name: "苏州联通A", host: "157.0.146.158"),
        GatewayEndpoint(name: "北京联通D", host: "39.156.69.198")
    ]

    public static func fraudDirect(variant: Int) -> GatewayPolicy {
        variant == 1 ? .fraudDirectB : .fraudDirectA
    }

    /// v88：百度直连（Mihomo X v1.9.82 `data/proxies/百度直连.yaml` 原样）。
    /// 与云盘/反诈的区别在于**不用 `@` 后缀**：免流身份由固定请求头承担
    /// （`Host: 153.3.236.22:443` + `X-T5-Auth: 683556433`），DPI 认这两行。
    /// 出口是百度 CDN 的 17 个入口（电信/联通/移动骨干 + 两个百度域名）。
    public static let baiduDirect = GatewayPolicy(
        name: "百度直连",
        note: "百度直连 · 免流身份走请求头（Host 153.3.236.22:443 + X-T5-Auth）",
        pathHost: "",
        delHost: true,
        identityHeaders: ["Host: 153.3.236.22:443", "X-T5-Auth: 683556433"],
        servers: baiduGateways
    )

    /// 百度直连的 17 个出口，名称与顺序照 Mihomo 配置。
    public static let baiduGateways: [GatewayEndpoint] = [
        GatewayEndpoint(name: "南京电信A", host: "180.101.50.208"),
        GatewayEndpoint(name: "南京电信B", host: "180.101.50.249"),
        GatewayEndpoint(name: "北京电信A", host: "220.181.7.1"),
        GatewayEndpoint(name: "北京电信B", host: "220.181.33.174"),
        GatewayEndpoint(name: "北京电信C", host: "220.181.111.189"),
        GatewayEndpoint(name: "广州电信A", host: "14.215.182.75"),
        GatewayEndpoint(name: "保定联通A", host: "110.242.70.68"),
        GatewayEndpoint(name: "保定联通C", host: "110.242.70.69"),
        GatewayEndpoint(name: "南京联通A", host: "153.3.237.117"),
        GatewayEndpoint(name: "苏州联通A", host: "157.0.146.158"),
        GatewayEndpoint(name: "南京移动A", host: "36.155.169.188"),
        GatewayEndpoint(name: "广州移动A", host: "183.240.98.84"),
        GatewayEndpoint(name: "百度域名A", host: "cloudnproxy.n.shifen.com"),
        GatewayEndpoint(name: "百度域名B", host: "cloudnproxy.baidu.com"),
        GatewayEndpoint(name: "北京电信D", host: "39.156.69.198"),
        GatewayEndpoint(name: "北京联通D", host: "39.156.69.198"),
        GatewayEndpoint(name: "北京移动D", host: "39.156.69.198")
    ]
}

/// 三套免流方案：联通云盘 / 反诈直连 / 百度直连。各自一份网关配置与 svpn 配置，互不覆盖。
public enum ProxyProfileKind: String, Codable, CaseIterable {
    case pan = "pan"
    case fraud = "fraud"
    /// v88：百度直连（免流身份走请求头，不是 `@` 后缀）。
    case baidu = "baidu"

    public var title: String {
        switch self {
        case .pan: return "联通云盘"
        case .fraud: return "反诈直连"
        case .baidu: return "百度直连"
        }
    }

    /// 该方案自己的网关配置文件（App Group 里）。
    public var gatewayFileName: String {
        switch self {
        case .pan: return TunnelConstants.gatewayFileName   // cloudpan-direct.json
        case .fraud: return "fraud-direct.json"
        case .baidu: return "baidu-direct.json"
        }
    }

    /// 该方案自己的 svpn 配置（改写规则/模板）：云盘沿用原来的 `svpn.json`。
    public var configFileName: String {
        switch self {
        case .pan: return TunnelConstants.configFileName     // svpn.json
        case .fraud: return "fraud-svpn.json"
        case .baidu: return "baidu-svpn.json"
        }
    }
}

public struct ProxyProfile: Codable, Equatable {

    /// 反诈两套白名单后缀的默认值（取自 Mihomo X `反诈直连A/B.yaml`），App 里可改。
    public static let defaultSuffixA = "dm.wo.com.cn"
    public static let defaultSuffixB = "dm.wo.com.cn:18080"

    public var kind: ProxyProfileKind
    /// 反诈直连当前用哪一套后缀（0=A、1=B）；云盘忽略。
    public var fraudVariant: Int
    /// 反诈 A/B 两套后缀，可编辑；改完会同步写进反诈配置的 https 模板。
    public var fraudSuffixA: String
    public var fraudSuffixB: String

    public init(kind: ProxyProfileKind = .pan,
                fraudVariant: Int = 0,
                fraudSuffixA: String = ProxyProfile.defaultSuffixA,
                fraudSuffixB: String = ProxyProfile.defaultSuffixB) {
        self.kind = kind
        self.fraudVariant = fraudVariant
        self.fraudSuffixA = fraudSuffixA
        self.fraudSuffixB = fraudSuffixB
    }

    enum CodingKeys: String, CodingKey {
        case kind, fraudVariant, fraudSuffixA, fraudSuffixB
    }

    /// 老版本只存了 kind/variant，缺字段时给默认值，不整份解码失败。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // v61：手厅方案已下线。老存档的 kind 是 "shouting"，按枚举名解码会失败退回 pan，
        // 这里先按字符串读再映射，顺手把老后缀换成反诈默认值，不把老用户降级。
        let rawKind = (try? container.decode(String.self, forKey: .kind)) ?? "pan"
        if let parsed = ProxyProfileKind(rawValue: rawKind) {
            kind = parsed
        } else {
            kind = rawKind == "shouting" ? .fraud : .pan
        }
        fraudVariant = (try? container.decode(Int.self, forKey: .fraudVariant)) ?? 0
        let a = (try? container.decode(String.self, forKey: .fraudSuffixA)) ?? ""
        let b = (try? container.decode(String.self, forKey: .fraudSuffixB)) ?? ""
        fraudSuffixA = ProxyProfile.sanitizedSuffix(a, fallback: ProxyProfile.defaultSuffixA)
        fraudSuffixB = ProxyProfile.sanitizedSuffix(b, fallback: ProxyProfile.defaultSuffixB)
    }

    /// v61：手厅的旧后缀一律视为无效（要求是把手厅配置彻底删掉）。
    static func sanitizedSuffix(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        let legacy = ["pull.free.video.10010.com", "shoutingtoutiao3.10010.com"]
        if legacy.contains(where: { trimmed.lowercased().contains($0) }) { return fallback }
        return trimmed
    }

    public var title: String { kind.title }

    /// 当前选中的反诈后缀。
    public var fraudSuffix: String {
        fraudVariant == 1 ? fraudSuffixB : fraudSuffixA
    }

    public var defaultPolicy: GatewayPolicy {
        switch kind {
        case .pan: return .cloudPanDirect
        case .fraud:
            return .fraudDirect(suffix: fraudSuffix,
                                   name: "反诈直连\(fraudVariant == 1 ? "B" : "A")")
        case .baidu: return .baiduDirect
        }
    }
}

/// 当前生效的方案存在 App Group：扩展每次 startTunnel 读一次，决定用哪套网关与后缀。
public enum ProfileStore {
    private static let fileName = "active-profile.json"

    public static func load() -> ProxyProfile {
        purgeLegacyFiles()
        guard let url = ConfigStore.containerURL()?.appendingPathComponent(fileName),
              let data = try? Data(contentsOf: url),
              let profile = try? JSONDecoder().decode(ProxyProfile.self, from: data) else {
            return ProxyProfile()
        }
        return profile
    }

    /// v61：手厅方案下线，删掉它遗留的两份文件（网关列表 + svpn 配置）。
    /// 每次 load 都试一次，文件不存在时失败无害。
    static func purgeLegacyFiles() {
        guard let dir = ConfigStore.containerURL() else { return }
        for name in ["shouting-svpn.json", "shouting-direct.json"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    @discardableResult
    public static func save(_ profile: ProxyProfile) -> Bool {
        guard let url = ConfigStore.containerURL()?.appendingPathComponent(fileName) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(profile) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}

/// Mihomo X v1.9.82 里三份免流配置的原文（App 内可直接查看、导出，便于对照网关与后缀）。
public enum ProfileYAML {
    public static func text(for profile: ProxyProfile) -> String {
        switch profile.kind {
        case .pan: return cloudPan
        case .fraud: return profile.fraudVariant == 1 ? fraudB : fraudA
        case .baidu: return baidu
        }
    }

    /// v88：百度直连原文。注意它**没有 `path:`/`del_host:`**，免流身份写在 `headers:` 里。
    public static let baidu = """
proxies:
  - name: 南京电信A
    server: 180.101.50.208
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 南京电信B
    server: 180.101.50.249
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 北京电信A
    server: 220.181.7.1
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 北京电信B
    server: 220.181.33.174
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 北京电信C
    server: 220.181.111.189
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 广州电信A
    server: 14.215.182.75
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 保定联通A
    server: 110.242.70.68
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 保定联通C
    server: 110.242.70.69
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 南京联通A
    server: 153.3.237.117
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 苏州联通A
    server: 157.0.146.158
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 南京移动A
    server: 36.155.169.188
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 广州移动A
    server: 183.240.98.84
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 百度域名A
    server: cloudnproxy.n.shifen.com
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 百度域名B
    server: cloudnproxy.baidu.com
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 北京电信D
    server: 39.156.69.198
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 北京联通D
    server: 39.156.69.198
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
  - name: 北京移动D
    server: 39.156.69.198
    type: http
    port: 443
    headers:
      Host: 153.3.236.22:443
      X-T5-Auth: 683556433
    udp: false
"""

    public static let cloudPan = """
proxies:
  - name: 保定联通A
    server: 110.242.70.68
    type: http
    port: 443
    path: "@hydownload.pan.wo.cn"
    del_host: true
    udp: false
  - name: 保定联通B
    server: 110.242.70.69
    type: http
    port: 443
    path: "@hydownload.pan.wo.cn"
    del_host: true
    udp: false
  - name: 南京联通A
    server: 153.3.237.117
    type: http
    port: 443
    path: "@hydownload.pan.wo.cn"
    del_host: true
    udp: false
  - name: 苏州联通A
    server: 157.0.146.158
    type: http
    port: 443
    path: "@hydownload.pan.wo.cn"
    del_host: true
    udp: false
  - name: 北京联通D
    server: 39.156.69.198
    type: http
    port: 443
    path: "@hydownload.pan.wo.cn"
    del_host: true
    udp: false
"""

    public static let fraudA = """
proxies:
  - name: 保定联通A
    server: 110.242.70.68
    type: http
    port: 443
    path: "@dm.wo.com.cn"
    del_host: true
    udp: false
  - name: 保定联通B
    server: 110.242.70.69
    type: http
    port: 443
    path: "@dm.wo.com.cn"
    del_host: true
    udp: false
  - name: 南京联通A
    server: 153.3.237.117
    type: http
    port: 443
    path: "@dm.wo.com.cn"
    del_host: true
    udp: false
  - name: 苏州联通A
    server: 157.0.146.158
    type: http
    port: 443
    path: "@dm.wo.com.cn"
    del_host: true
    udp: false
  - name: 北京联通D
    server: 39.156.69.198
    type: http
    port: 443
    path: "@dm.wo.com.cn"
    del_host: true
    udp: false
"""

    public static let fraudB = """
proxies:
  - name: 保定联通A
    server: 110.242.70.68
    type: http
    port: 443
    path: "@dm.wo.com.cn:18080"
    del_host: true
    udp: false
  - name: 保定联通B
    server: 110.242.70.69
    type: http
    port: 443
    path: "@dm.wo.com.cn:18080"
    del_host: true
    udp: false
  - name: 南京联通A
    server: 153.3.237.117
    type: http
    port: 443
    path: "@dm.wo.com.cn:18080"
    del_host: true
    udp: false
  - name: 苏州联通A
    server: 157.0.146.158
    type: http
    port: 443
    path: "@dm.wo.com.cn:18080"
    del_host: true
    udp: false
  - name: 北京联通D
    server: 39.156.69.198
    type: http
    port: 443
    path: "@dm.wo.com.cn:18080"
    del_host: true
    udp: false
"""
}

/// 网关握手报文的构造，单独抽出来便于逐字节回归。
public enum GatewayHandshake {

    /// 建立隧道用的请求。
    ///
    /// **v41 的核心修正**：`CONNECT <真实域名>:<端口>@<白名单域名> HTTP/1.1`。
    /// - squid 只取 `host:port` 前缀做真实转发，`@` 之后当 userinfo 忽略（实测：
    ///   带端口时 200 且 TLS 证书是真实站点的；不带端口会 503 ERR_DNS_FAIL）；
    /// - 运营商 DPI 读同一行明文里的白名单域名，把这条连接归入联通云盘定向免流。
    ///
    /// 旧实现只发 `CONNECT host:port`，能上网但没有任何免流标识 —— 那是「走网关却一分不免」的根因。
    public static func connectRequest(host: String, port: Int,
                                      suffix: String? = nil,
                                      delHost: Bool = true,
                                      identityHeaders: [String]? = nil) -> Data {
        let authority = "\(host):\(port)"
        var line = "CONNECT " + authority
        if let identityHeaders, !identityHeaders.isEmpty {
            // v88：百度直连形态——CONNECT 行不带 `@后缀`，身份靠下面的固定请求头。
        } else if let suffix, !suffix.isEmpty {
            line += "@" + suffix
        }
        line += " HTTP/1.1\r\n"
        if let identityHeaders, !identityHeaders.isEmpty {
            for header in identityHeaders where !header.isEmpty {
                line += header.hasSuffix("\r\n") ? header : header + "\r\n"
            }
        } else if !delHost {
            line += "Host: \(authority)\r\n"     // 网关见非空 Host 会 403，默认不写
        }
        line += "\r\n"
        return Data(line.utf8)
    }

    /// 从网关响应里取状态码；不是 `HTTP/1.x 200` 就返回 nil。
    public static func statusCode(in data: Data) -> Int? {
        guard let text = String(data: data, encoding: .utf8),
              let firstLine = text.components(separatedBy: "\r\n").first else { return nil }
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/") else { return nil }
        return Int(parts[1])
    }
}

/// 系统代理地址的两种走法。
public enum ProxyAddressMode: String, CaseIterable {
    /// 127.0.0.1：任何时刻都能监听，但个别系统版本可能不采纳为代理服务地址。
    case loopback
    /// 198.18.0.1：隧道自身地址，并把它的 /32 纳入 `includedRoutes`，
    /// 让系统把「发往代理的连接」视作隧道路由内的目标。
    case tunnel

    public var displayName: String {
        switch self {
        case .loopback: return "127.0.0.1"
        case .tunnel: return "198.18.0.1（隧道地址）"
        }
    }

    public var proxyHost: String {
        switch self {
        case .loopback: return TunnelConstants.listenHost
        case .tunnel: return TunnelConstants.tunnelAddress
        }
    }

    public static func decode(_ raw: Any?) -> ProxyAddressMode? {
        guard let text = raw as? String else { return nil }
        return ProxyAddressMode(rawValue: text)
    }
}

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
    /// v88：显式点名「哪些主机才改写」。
    ///
    /// 云盘/反诈是从模板里的 `@后缀` 反推 `matchHosts`，而百度直连的免流身份写在请求头里、
    /// 模板里没有后缀，反推不出要改写哪些站点 —— 这类方案直接给出名单（百度系域名）。
    public var matchHostsOverride: [String]?

    public init(name: String, note: String, api: API, core: Core,
                matchHostsOverride: [String]? = nil) {
        self.name = name
        self.note = note
        self.api = api
        self.core = core
        self.matchHostsOverride = matchHostsOverride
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

    /// 反诈直连的默认配置：结构照 `svpn.json`，把 https 模板里的白名单后缀换成反诈的。
    static func fraud(suffix: String) -> ProxyConfig {
        var config = ProxyConfig.fallback
        config.name = "联通反诈直连"
        config.note = "反诈直连 · 后缀 \(suffix)"
        config.core.https.ip = ""
        config.core.https.first = "[M] [H]@\(suffix) [V]\r\n"
        return config
    }

    /// v88：百度直连的默认配置。
    ///
    /// 与云盘/反诈的差别：
    /// - 模板里没有 `@后缀`，免流身份是 `Host: 153.3.236.22:443` + `X-T5-Auth: 683556433`；
    /// - 改写目标固定到百度这个入口 IP（与 Host 头一致），`forward = false`；
    /// - `matchHostsOverride` 直接点名百度系域名 —— 没有后缀就反推不出要改写谁，
    ///   不点名的话整机流量都会被改写，那是「开隧道就断网」的老坑。
    static func baidu() -> ProxyConfig {
        var config = ProxyConfig.fallback
        config.name = "百度直连"
        config.note = "百度直连 · 免流身份走请求头（Host 153.3.236.22:443 + X-T5-Auth）"
        config.core.http.ip = ""
        config.core.https.ip = "153.3.236.22"
        config.core.https.forward = false
        config.core.https.del = "Host,X-Online-Host"
        config.core.https.first = "[M] [H] [V]\r\nHost: 153.3.236.22:443\r\nX-T5-Auth: 683556433\r\n"
        config.matchHostsOverride = baiduMatchHosts
        return config
    }

    /// 百度直连点名的域名族（只会改写这些站点，其余照旧直连）。
    static let baiduMatchHosts = [
        "baidu.com", "baidubce.com", "bcebos.com", "bdstatic.com",
        "bdimg.com", "shifen.com", "nuomi.com", "baidupcs.com"
    ]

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

    /// 规则点名的主机集合：只有它们会被改写，其余一律直连。
    ///
    /// 来源两处：HTTPS 模板里 `[H]@域名` 的白名单域名，以及两条模板中出现的域名。
    /// 模板里的 IPv4（如 `153.3.236.22`）不作为匹配条件，它是改写后的对端而不是目标。
    var matchHosts: [String] {
        var hosts: [String] = []

        func add(_ value: String?) {
            guard let value, !value.isEmpty else { return }
            guard !Self.isValidIPv4(value) else { return }
            guard !hosts.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) else { return }
            hosts.append(value.lowercased())
        }

        // v88：显式名单优先（百度直连靠请求头标识，模板里没有后缀可反推）。
        if let override = matchHostsOverride, !override.isEmpty {
            for value in override { add(value) }
            return hosts
        }

        add(Self.whitelistHost(inTemplate: core.https.first))
        for template in [core.http.first, core.https.first] {
            for candidate in Self.domains(inTemplate: template) {
                add(candidate)
            }
        }
        return hosts
    }

    /// 目标主机是否命中规则（含子域名）。
    func matches(host: String) -> Bool {
        let target = host.lowercased()
        guard !target.isEmpty else { return false }
        return matchHosts.contains { rule in
            target == rule || target.hasSuffix("." + rule)
        }
    }

    /// 从模板文本里挑出形如 `a.b.c` 的域名：至少一个点、含字母、不是 IPv4。
    static func domains(inTemplate template: String) -> [String] {
        let separators = CharacterSet(charactersIn: " \r\n\t/[]@:?&=#<>\"'")
        var result: [String] = []
        for token in template.components(separatedBy: separators) {
            var value = token.lowercased()
            while value.hasSuffix(".") || value.hasSuffix(",") {
                value.removeLast()
            }
            guard value.contains("."),
                  value.count >= 4,
                  value.rangeOfCharacter(from: CharacterSet.letters) != nil,
                  !isValidIPv4(value),
                  !value.contains("://") else { continue }
            result.append(value)
        }
        return result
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

    /// 速率（字节/秒）转人话，给实时图表用。
    public static func rate(_ value: Double) -> String {
        guard value >= 1 else { return "0 B/s" }
        if value < 1024 { return String(format: "%.0f B/s", value) }
        if value < 1024 * 1024 { return String(format: "%.1f KB/s", value / 1024) }
        return String(format: "%.2f MB/s", value / 1024 / 1024)
    }

    public static func bytes(_ value: Int) -> String {
        guard value > 0 else { return "0 B" }
        let d = Double(value)
        if value < 1024 { return "\(value) B" }
        if d < 1024 * 1024 { return String(format: "%.1f KB", d / 1024) }
        if d < 1024 * 1024 * 1024 { return String(format: "%.1f MB", d / 1024 / 1024) }
        return String(format: "%.2f GB", d / 1024 / 1024 / 1024)
    }
}


/// v63：哪些 TCP 端口可以让免流网关碰。
///
/// 2026-12-01 对着五个联通网关（110.242.70.68/69、153.3.237.117、157.0.146.158、39.156.69.198）
/// 和云盘官方出口 220.181.7.1 做了端口与域名实测，结论：
/// - 目标端口真的在监听 HTTP 时（`wup.imtt.qq.com:8080`、`157.148.63.107:8080`、
///   `dm.wo.com.cn:18080`）网关回 200，说明网关并不是「只接 80/443」；
/// - 目标端口没开时网关既不回 403 也不回 503，而是**挂住 6 秒以上才超时**，
///   所以非常规端口必须先试、失败就尽快回退，否则每条连接都白等；
/// - squid 的 safe_ports 白名单会对 21/22/25/53/123/465/993/995/554 直接回
///   `403 ERR_ACCESS_DENIED`（实测全 403），这些端口给网关只会把本来能通的服务打死。
public enum GatewayPortPolicy {

    /// 必须直连、绝不给网关的端口。
    ///
    /// v64 的两处修正（都有实测/日志依据）：
    /// - **14000 移出黑名单**：上一版把 QQ 的 14000 一起排除了，但 QQ 空间视频真正的传输通道
    ///   就是 `123.125.0.210:14000`、`153.3.244.48:14000`，实测网关 CONNECT 直接 200（57–81ms）。
    ///   视频播不动正是因为它被排除、只能走计费直连（日志里 3.2MB 用了 116 秒）。
    /// - **8081 加入黑名单**：`ins-*.ias.tencent-cloud.net:8081` 在日志里 242 条，每条都被网关
    ///   晾 4.4 秒只回 109 字节错误页，纯浪费。
    /// 5533/5005/5010 保持直连：实测网关对它们只回 503，且是 P2P 私有协议，走网关没意义。
    public static let forcedDirect: Set<Int> = [
        21, 22, 23, 25,           // 文件/邮件/SSH/ftp
        53, 123,                  // DNS / NTP
        110, 143, 465, 587,       // 收信与提交邮件
        993, 995, 554,            // IMAPS / POP3S / RTSP
        5223, 5228,               // APNs：走网关会掉推送，Apple 也校验来源
        5533, 5005, 5010,         // QQ 的 P2P 私有协议：实测网关 503
        8081                      // 腾讯云监控上报：实测网关只回 109 字节错误页
    ]

    /// 常规网页端口：直接走网关，不必额外试探。
    public static func isWeb(_ port: Int) -> Bool {
        port == 80 || port == 443 || (8000...8999).contains(port)
    }

    /// 这个端口能不能交给网关。
    public static func allowsGateway(_ port: Int) -> Bool {
        guard port > 0, port <= 65535 else { return false }
        return !forcedDirect.contains(port)
    }

    /// 网关建连/握手超时（秒）。常规端口给 4 秒；非常规端口 3 秒——实测网关对没开的目标端口
    /// 要 6 秒才判超时，等满 4 秒已经白亏，3 秒足够判定（正常握手只要 40–130ms）。
    public static func probeTimeout(port: Int) -> TimeInterval {
        isWeb(port) ? 4 : 3
    }
}

/// v63：某个 `host:port` 走网关白等超时一次之后，短期内直接直连，不再每条新连接都赔一次超时。
/// 键按 host+port 分开，所以「同一个域名换了个端口」不会互相拖累。
public final class GatewaySkipCache {

    public static let shared = GatewaySkipCache()

    private let lock = NSLock()
    private var until: [String: Date] = [:]

    private func key(_ host: String, _ port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    /// 记一次失败：接下来 `seconds` 秒内同 host:port 直接走直连。
    public func skip(host: String, port: Int, seconds: TimeInterval) {
        guard !host.isEmpty, port > 0, port <= 65535 else { return }
        lock.lock(); defer { lock.unlock() }
        if until.count > 512 { until.removeAll(keepingCapacity: true) }   // 兜底，别无限涨
        until[key(host, port)] = Date().addingTimeInterval(seconds)
    }

    public func isSkipped(host: String, port: Int) -> Bool {
        guard !host.isEmpty, port > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let expiry = until[key(host, port)] else { return false }
        if Date() < expiry { return true }
        until.removeValue(forKey: key(host, port))
        return false
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        until.removeAll(keepingCapacity: true)
    }
}

/// v63：目标主机的形态判断。
///
/// 网关只认「域名 + 端口」的 CONNECT，纯 IP 只有 IPv4 实测能过；IPv6 字面量（含冒号）塞进
/// `CONNECT 2408:871a:1901:15:2e:::443:443@后缀` 这种形态会被 squid 一律 403。
/// 日志里 34 条 `未完成` 全是这种 IPv6 目标，每条都要 5 个网关 × 4 秒串完才放弃，
/// App 侧早就超时了——QQ 空间的视频/图片 CDN 走 IPv6 时就是这么卡死的。
public enum GatewayHostPolicy {

    /// 是不是 IPv6 字面量（`::1`、`2408:...`、`[2408::1]` 都算）。
    public static func isIPv6Literal(_ host: String) -> Bool {
        var value = host.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        guard !value.isEmpty, !value.contains("@") else { return false }
        // 域名不会有两个以上冒号，也不会全是十六进制分组。
        return value.filter { $0 == ":" }.count >= 2
    }

    /// 值不值得交给网关试。
    public static func canUseGateway(_ host: String) -> Bool {
        !host.isEmpty && !isIPv6Literal(host)
    }
}

/// v64：一律直连、不给网关的主机白名单。
///
/// 日志里 `api.ipify.org` 走网关是 `exit=未完成 ms=4733`——网关连不上它，
/// 「显示当前 IP」这个功能就一直查不出来。IP 查询本身没有免流价值，
/// 直接把这几家查询服务钉死成直连，功能才稳。
public enum DirectHostPolicy {

    private static let hosts: Set<String> = [
        "api.ipify.org",
        "ipify.org",
        "myip.ipip.net",
        "ipip.net",
        "ipinfo.io",
        "api.ip.sb",
        "ip.sb",
        "ifconfig.me",
        "icanhazip.com"
    ]

    public static func isDirectOnly(_ host: String) -> Bool {
        let value = host.lowercased()
        if hosts.contains(value) { return true }
        return hosts.contains { value.hasSuffix("." + $0) }
    }
}
