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