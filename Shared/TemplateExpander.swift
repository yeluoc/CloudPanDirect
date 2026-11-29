import Foundation

/// `svpn.json` 的改写模板展开器。
///
/// 模板来自 Android 侧，占位符含义固定：
/// - `[M]` 请求方法
/// - `[H]` 连接目标的 `host:port`（`ip` 为空时是原始域名）
/// - `[U]` 原始请求的路径与查询串
/// - `[V]` HTTP 版本
///
/// 由于两条模板的写法不同（HTTP 模板自带 `http://`，HTTPS 模板用 `[H]@白名单域名`
/// 的 userinfo 写法），展开后统一做一次目标规范化：若请求目标既不以 `/` 开头、
/// 也不含 `://`，则补上 `http://`，从而得到 `http://ip:port@白名单域名` 这种
/// 连接地址与 Host 分离的写法。
public enum TemplateExpander {

    public static func expand(_ template: String,
                              method: String,
                              authority: String,
                              path: String,
                              version: String) -> String {
        var text = template
        text = text.replacingOccurrences(of: "[M]", with: method)
        text = text.replacingOccurrences(of: "[H]", with: authority)
        text = text.replacingOccurrences(of: "[U]", with: path)
        text = text.replacingOccurrences(of: "[V]", with: version)
        text = normalizeRequestTarget(in: text)

        // HTTPS 模板 `[M] [H]@白名单域名 [V]` 没有 [U] 占位符，展开后只剩主机部分。
        // 直接发出去会把所有请求都打到根路径，因此这里把原始路径补回 authority 之后，
        // 既保持模板语义（连接地址与 Host 分离），又不丢失请求的资源路径。
        if !template.contains("[U]") {
            text = ensurePath(in: text, path: path)
        }
        return text
    }

    /// 若请求行里的绝对目标只有 authority 而没有路径，就把原始路径接到后面。
    public static func ensurePath(in text: String, path: String) -> String {
        guard !path.isEmpty, let schemeRange = text.range(of: "://") else { return text }
        let afterScheme = text[schemeRange.upperBound...]
        guard let end = afterScheme.firstIndex(where: { $0 == " " || $0 == "\r" || $0 == "\n" }) else {
            return text
        }
        let authorityPart = afterScheme[..<end]
        guard !authorityPart.contains("/") else { return text }
        var updated = text
        updated.insert(contentsOf: path, at: end)
        return updated
    }

    /// 只对第一行（请求行）做目标规范化，注入的头保持原样。
    public static func normalizeRequestTarget(in text: String) -> String {
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return text }
        var tokens = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard tokens.count >= 2 else { return text }

        let target = String(tokens[1])
        guard !target.hasPrefix("/"), !target.contains("://") else { return text }

        tokens[1] = Substring("http://" + target)
        lines[0] = tokens.joined(separator: " ")
        return lines.joined(separator: "\r\n")
    }

    /// 取原始请求目标的路径部分：绝对形式 `http://host:port/a?b` 只保留 `/a?b`。
    public static func pathAndQuery(from target: String) -> String {
        if let schemeRange = target.range(of: "://") {
            let rest = target[schemeRange.upperBound...]
            if let slash = rest.firstIndex(of: "/") {
                return String(rest[slash...])
            }
            return "/"
        }
        return target.hasPrefix("/") ? target : "/" + target
    }

    /// 从 `host:port` 形式的 authority 里拆出主机名与端口。
    public static func splitAuthority(_ authority: String, defaultPort: Int) -> (host: String, port: Int) {
        let trimmed = authority.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") {
            // IPv6 字面量： [::1]:443
            guard let close = trimmed.firstIndex(of: "]") else { return (trimmed, defaultPort) }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let after = trimmed[trimmed.index(after: close)...]
            if after.hasPrefix(":"), let port = Int(after.dropFirst()) {
                return (host, port)
            }
            return (host, defaultPort)
        }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = Int(parts[1]) {
            return (String(parts[0]), port)
        }
        return (trimmed, defaultPort)
    }

    /// authority 拼接：默认端口不写入。
    public static func authority(host: String, port: Int, defaultPort: Int) -> String {
        port == defaultPort ? host : "\(host):\(port)"
    }
}