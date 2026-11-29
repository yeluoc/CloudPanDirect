import Foundation
import os

/// App Group，用于 App 与扩展共享配置文件。
public enum AppGroup {
    public static let identifier = "group.com.zaka.baidudirect"
}

/// 配置的读取与写入。优先 App Group 共享目录，其次扩展内置资源，最后用兜底常量。
public enum ConfigStore {

    public static func containerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier)
    }

    public static func configURL() -> URL? {
        containerURL()?.appendingPathComponent(TunnelConstants.configFileName)
    }

    public static func load(from url: URL) -> ProxyConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    public static func decode(_ data: Data) -> ProxyConfig? {
        do {
            return try JSONDecoder().decode(ProxyConfig.self, from: data)
        } catch {
            ProxyLog.error("配置解析失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 读取顺序：App Group → Bundle 内 svpn.json → 内置兜底配置。
    public static func load(bundle: Bundle = .main) -> ProxyConfig {
        if let url = configURL(), let config = load(from: url), config.validationIssues().isEmpty {
            return config
        }
        if let url = bundle.url(forResource: "svpn", withExtension: "json"),
           let config = load(from: url),
           config.validationIssues().isEmpty {
            return config
        }
        return .fallback
    }

    /// 免流网关：App Group 里有 `cloudpan-direct.json` 就用它（可在 App 里覆盖），
    /// 否则用内置的「云盘直连」策略（取自 Mihomo X v1.9.82）。
    public static func loadGateway() -> GatewayPolicy? {
        if let url = containerURL()?.appendingPathComponent(TunnelConstants.gatewayFileName),
           let data = try? Data(contentsOf: url),
           let policy = try? JSONDecoder().decode(GatewayPolicy.self, from: data),
           !policy.servers.isEmpty {
            return policy
        }
        return .cloudPanDirect
    }

    /// 把配置写回 App Group，扩展在下次启动隧道时读取。
    @discardableResult
    public static func save(_ config: ProxyConfig) -> Bool {
        guard let url = configURL() else {
            ProxyLog.error("App Group 不可用，无法保存配置")
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(config)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            ProxyLog.error("配置写入失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 原始 JSON 文本，供 App 内的配置编辑器展示。
    public static func rawJSON(bundle: Bundle = .main) -> String {
        if let url = configURL(), let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        if let url = bundle.url(forResource: "svpn", withExtension: "json"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        if let data = try? encoder.encode(ProxyConfig.fallback), let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{}"
    }

    /// 用编辑器里的文本覆盖共享配置；文本不合法时不落盘。
    public static func saveRawJSON(_ text: String) -> Result<ProxyConfig, ConfigError> {
        guard let data = text.data(using: .utf8) else {
            return .failure(.invalidJSON("文本无法按 UTF-8 编码"))
        }
        guard let config = decode(data) else {
            return .failure(.invalidJSON("字段结构与 svpn.json 不一致"))
        }
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            return .failure(.invalidValues(issues))
        }
        guard save(config) else {
            return .failure(.storageUnavailable)
        }
        return .success(config)
    }
}

public enum ConfigError: LocalizedError {
    case invalidJSON(String)
    case invalidValues([String])
    case storageUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail):
            return "JSON 不合法：\(detail)"
        case .invalidValues(let issues):
            return "配置取值异常：\n" + issues.joined(separator: "\n")
        case .storageUnavailable:
            return "无法写入 App Group 共享目录，请检查 App Group 能力是否开启"
        }
    }
}

/// 统一日志出口：os_log 给 Console.app 看，同时按行落到 App Group 里的文本文件，
/// 这样在没有 Mac、拿不到 Console 的情况下，手机上的 App 也能直接看到扩展干了什么。
public enum ProxyLog {

    private static let logger = Logger(subsystem: "com.zaka.baidudirect", category: "proxy")
    private static let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.log")
    private static let maxLines = 400
    private static let fileName = "proxy.log"

    public static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        append("I", message)
    }

    public static func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
    }

    public static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        append("E", message)
    }

    public static func fileURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier)?
            .appendingPathComponent(fileName)
    }

    /// 读最近若干条日志，供 App 诊断区展示。
    public static func recentLines(limit: Int = 40) -> [String] {
        guard let url = fileURL(), let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        return Array(lines.suffix(max(1, limit)))
    }

    public static func clearFile() {
        guard let url = fileURL() else { return }
        try? Data().write(to: url, options: .atomic)
    }

    private static func append(_ level: String, _ message: String) {
        queue.async {
            guard let url = fileURL() else { return }
            let stamp = timestamp()
            var lines = (try? String(contentsOf: url, encoding: .utf8))?
                .components(separatedBy: "\n")
                .filter { !$0.isEmpty } ?? []
            lines.append("\(stamp) \(level) \(message)")
            if lines.count > maxLines {
                lines.removeFirst(lines.count - maxLines)
            }
            let text = lines.joined(separator: "\n") + "\n"
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }
}
