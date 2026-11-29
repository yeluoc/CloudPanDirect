import Foundation
import os

/// 主 App 与网络扩展共用的常量。
public enum TunnelConstants {
    /// 网络扩展的 Bundle Identifier，必须与工程里的 Extension target 一致。
    public static let providerBundleIdentifier = "com.zaka.baidudirect.tunnel"
    /// 本地代理监听地址与端口，扩展与 App 两侧都从这里取值。
    public static let listenHost = "127.0.0.1"
    public static let listenPort: UInt16 = 7078
    /// 配置文件名，沿用 Android 侧的命名，方便直接复制原文件。
    public static let configFileName = "svpn.json"
    /// 通过 providerConfiguration 传给扩展的键。
    public static let providerConfigKey = "configFileName"
    /// 接管模式开关：默认路由是否进隧道。
    public static let fullTunnelKey = "fullTunnel"
}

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

/// 统一日志出口，App 与扩展共用 subsystem，便于在 Console.app 里按进程过滤。
public enum ProxyLog {
    private static let logger = Logger(subsystem: "com.zaka.baidudirect", category: "proxy")

    public static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    public static func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
    }

    public static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}