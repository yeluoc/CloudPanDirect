import Foundation

/// v79：用户可编辑的「域名直连名单」。
///
/// 命中名单的目标一律直连，不再先试免流网关。修的是一类固定浪费：
/// `*.bcebos.com` / `*.baidubce.com` 走网关恒 403、`*.queniuak.com` 走网关仍被 DPI 计费，
/// 每个域名都要白等一轮网关超时（`GatewayPortPolicy.probeTimeout`）才回退直连。
///
/// 存放：App Group 的 UserDefaults（键 `direct.allowlist`），与 `us.dropQUIC` 同一套机制——
/// 扩展侧 2 秒刷新一次，App 里改完不用重连隧道，最迟 2 秒后新连接就按新名单走。
public enum DirectAllowlist {

    /// UserDefaults 键。App 与扩展都读同一个 suite。
    public static let storageKey = "direct.allowlist"

    /// 首次使用时的预置项：网关侧实测必失败的两个域名族。
    /// 只在键不存在时用；用户清空后不会再被塞回来。
    public static let builtInDefaults = ["bcebos.com", "baidubce.com"]

    /// 扩展侧 2 秒缓存，避免每个连接都读一次 UserDefaults。
    private static let lock = NSLock()
    private static var cached: [String]?
    private static var cachedAt = Date.distantFuture
    private static let cacheInterval: TimeInterval = 2

    private static var store: UserDefaults? {
        UserDefaults(suiteName: AppGroup.identifier)
    }

    /// 用户存着的原始条目（未归一化），用于界面回显。
    public static func rawDomains() -> [String] {
        guard let store else { return builtInDefaults }
        guard let list = store.stringArray(forKey: storageKey) else { return builtInDefaults }
        return list
    }

    /// 归一化后的名单：去掉 `*.`/`.`/空白、转小写、去重、剔除空项。
    public static func domains() -> [String] {
        lock.lock()
        if let cached, Date() < cachedAt {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let normalized = normalizeAll(rawDomains())
        lock.lock()
        cached = normalized
        cachedAt = Date().addingTimeInterval(cacheInterval)
        lock.unlock()
        return normalized
    }

    /// 保存：写盘并立刻让本进程的缓存失效（另一侧最多 2 秒后跟上）。
    public static func save(_ list: [String]) {
        let normalized = normalizeAll(list)
        store?.set(normalized, forKey: storageKey)
        lock.lock()
        cached = normalized
        cachedAt = Date().addingTimeInterval(cacheInterval)
        lock.unlock()
    }

    /// 恢复预置名单。
    public static func reset() {
        save(builtInDefaults)
    }

    /// 单条输入归一化：`*.Example.com` / `.example.com` / ` example.com ` 都变成 `example.com`。
    /// 认不出来的（带空格、带斜杠、带端口）返回 nil，界面据此提示。
    public static func normalize(_ line: String) -> String? {
        var value = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("*.") { value = String(value.dropFirst(2)) }
        while value.hasPrefix(".") { value = String(value.dropFirst()) }
        while value.hasSuffix(".") { value = String(value.dropLast()) }
        guard !value.isEmpty, !value.contains(" "), !value.contains("/"), !value.contains(":") else {
            return nil
        }
        // 至少得像域名：含点、无通配符残留、字符集合法。
        guard value.contains("."), !value.contains("*") else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        guard value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }

    /// 批量归一化 + 去重（保持原顺序）。
    public static func normalizeAll(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in list {
            guard let value = normalize(line), !seen.contains(value) else { continue }
            seen.insert(value)
            result.append(value)
        }
        return result
    }

    /// v81：自动补充开关（只影响 App 侧采集，已存名单不受影响）。
    private static let autoKey = "direct.autoHarvest"

    public static var autoHarvestEnabled: Bool {
        get { (UserDefaults.standard.object(forKey: autoKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoKey) }
    }

    /// 从日志里挑出「网关返回 403」的目标域名。
    /// 归并规则：同一注册域出现 ≥2 个不同子域时收成注册域（`*.bcebos.com` 这种全家 403 的情况）；
    /// 只出现过一次 403 时按精确域名记，避免误伤同域下本来能免流的子域。
    public static func harvest(from lines: [String]) -> [String] {
        var hosts = Set<String>()
        for line in lines {
            guard let range = line.range(of: "GATEWAY403 host=") else { continue }
            let tail = line[range.upperBound...]
            let raw = tail.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            // v86（评审 MINOR）：403 目标是裸 IP 时不进名单——名单是域名后缀匹配，塞 IP 既无意义也污染界面。
            if let value = normalize(raw), !isIPv4Literal(value) { hosts.insert(value) }
        }
        guard !hosts.isEmpty else { return [] }

        var grouped: [String: Set<String>] = [:]
        for host in hosts { grouped[registrableDomain(host), default: []].insert(host) }
        var candidates: [String] = []
        for (domain, subs) in grouped {
            if subs.count >= 2 { candidates.append(domain) } else { candidates.append(contentsOf: subs) }
        }

        let existing = domains()
        let fresh = candidates.filter { candidate in
            !existing.contains { $0 == candidate || candidate.hasSuffix("." + $0) }
        }
        return Array(Set(fresh)).sorted()
    }

    /// 采集并落盘，返回真正新增的条目。
    @discardableResult
    public static func autoHarvest(from lines: [String]) -> [String] {
        let fresh = harvest(from: lines)
        guard !fresh.isEmpty else { return [] }
        save(domains() + fresh)
        return fresh
    }

    /// v86：判断是不是 IPv4 字面量（403 目标常常是裸 IP，不该进域名名单）。
    static func isIPv4Literal(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let number = Int(part), String(number) == part, (0...255).contains(number) else { return false }
            return true
        }
    }

    /// 注册域（eTLD+1）的简化算法：常见多段后缀取三段，其余取两段。
    static func registrableDomain(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count >= 2 else { return host }
        let multiLevel = ["com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn",
                          "co.uk", "com.hk", "com.tw", "co.jp", "com.au"]
        let lastTwo = labels.suffix(2).joined(separator: ".")
        if multiLevel.contains(lastTwo), labels.count >= 3 {
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }

    /// 目标域名是否命中名单（后缀匹配：`bcebos.com` 命中 `x.bcebos.com` 与 `bcebos.com`）。
    public static func matches(_ host: String) -> Bool {
        matches(host, in: domains())
    }

    /// 纯函数版本：规则引擎与测试不需要读 UserDefaults，直接把名单传进来。
    public static func matches(_ host: String, in list: [String]) -> Bool {
        guard !list.isEmpty else { return false }
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") { value = String(value.dropLast()) }
        guard !value.isEmpty else { return false }
        for suffix in list where !suffix.isEmpty {
            if value == suffix { return true }
            if value.hasSuffix("." + suffix) { return true }
        }
        return false
    }
}