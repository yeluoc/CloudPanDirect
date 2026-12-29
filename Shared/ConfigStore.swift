import Foundation
#if canImport(os)
import os
#endif

/// App Group，用于 App 与扩展共享配置文件。
///
/// v101：不再为未授权的签名环境留任何回退容器 —— 拿不到 App Group 就是拿不到，
/// 功能改由「配置与方案随隧道配置内联下发 + 日志内存兜底」承担（v99/v100 已完成）。
///
/// v102u：应用组标识按以下顺序解析，保证主 App 与扩展指到同一个容器：
/// 1. Info.plist 的 `CloudPanAppGroup`（工程里显式配、且与签名 entitlements 一致的那组）；
/// 2. 包内 `embedded.mobileprovision` 的 Entitlements —— 多组并存时必须优先取 Info.plist
///    指定的那组，不再盲取 `groups.first`；
/// 3. 兜底默认值。
///
/// 旧实现把描述文件里的第一组当结果，而描述文件往往同时授权多组（例如
/// `group…16 / 17 / 18 / 20 / 19`，不同 Team 的描述文件顺序还不同）。一旦第一组不是
/// 签名 entitlements 实际申请的那组，`containerURL(forSecurityApplicationGroupIdentifier:)`
/// 就返回 nil，界面一直显示「App Group 不可用」，配置/日志/名单读写全部失效。
public enum AppGroup {

    /// 当前证书（Team 75AAPE8UQH）的 App Group。
    public static let fallbackIdentifier = "group.5b8c7c11a4d1.16"

    public static let identifier: String = resolve()

    private static func resolve() -> String {
        let configured = infoPlistGroup()
        let profileGroups = profileGroups()
        // v102v：描述文件通常同时授权多组（.16~.20），签名 entitlements 现在也把授权的组全列上。
        // 以「containerURL 实测能拿到容器」为准选组 —— 拿不到容器的组不管怎么写都返回 nil。
        // App 与扩展各自按同一顺序（先 Info.plist 的组，再描述文件顺序）探测，结果一致。
        let candidates = candidateGroups(configured: configured, profileGroups: profileGroups)
        if let usable = firstUsableGroup(candidates) { return usable }
        // 没条件实测（Linux 回归 / 描述文件读不到）时走原来的静态选择：
        // Info.plist 指定的组若在描述文件授权列表里，就是签名实际用的那组；
        // 不在列表里（例如被其他工具换 profile 重签）再退回描述文件里的组，避免拿一个未授权的组。
        if let configured, profileGroups.isEmpty || profileGroups.contains(configured) {
            return configured
        }
        if let group = selectGroup(from: profileGroups, preferred: configured) {
            return group
        }
        if let configured { return configured }
        return fallbackIdentifier
    }

    /// v102v：组候选顺序 —— Info.plist 指定的组优先，其后按描述文件授权顺序补齐（去重）。
    static func candidateGroups(configured: String?, profileGroups: [String]) -> [String] {
        var out: [String] = []
        if let cleaned = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            out.append(cleaned)
        }
        for raw in profileGroups {
            let group = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !group.isEmpty, !out.contains(group) else { continue }
            out.append(group)
        }
        return out
    }

    /// v102v：返回第一个真能拿到共享容器的组（containerURL 非 nil）；都拿不到返回 nil。
    private static func firstUsableGroup(_ candidates: [String]) -> String? {
        #if canImport(os)
        for group in candidates where FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil {
            return group
        }
        #endif
        _ = candidates
        return nil
    }

    private static func infoPlistGroup() -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "CloudPanAppGroup") as? String else {
            return nil
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 从包内描述文件里读全部授权应用组（证书签的包一定有这一份）。
    private static func profileGroups() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: .backwards),
              start.lowerBound < end.upperBound else {
            return []
        }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let object = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let plist = object as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups
    }

    /// v102v：App Group 明细（显示在「运行诊断」和导出日志里），可直接看出是哪一层拿不到容器：
    /// 解析到的组 / Info.plist 配置 / 描述文件授权 / containerURL 是否为 nil / 写探针结果。
    public static let diagnosticText: String = makeDiagnosticText()

    private static func makeDiagnosticText() -> String {
        let id = identifier
        let configured = infoPlistGroup() ?? "无"
        let groups = profileGroups()
        var container = "containerURL=nil"
        var probe = "未测"
        #if canImport(os)
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) {
            container = "containerURL存在"
            let probeURL = url.appendingPathComponent(".write-probe")
            do {
                try Data("ok".utf8).write(to: probeURL, options: .atomic)
                try? FileManager.default.removeItem(at: probeURL)
                probe = "可写"
            } catch {
                probe = "写失败(\(error.localizedDescription))"
            }
        }
        #endif
        let inProfile = groups.contains(id)
        return "组=\(id)；Info.plist=\(configured)；描述文件授权\(groups.count)组\(inProfile ? "含本组" : "不含本组")；\(container)；写探针=\(probe)"
    }

    /// 多组并存时优先取期望的那组；期望组不在列表里才退回第一组（描述文件顺序不代表签名申请的那组）。
    static func selectGroup(from groups: [String], preferred: String? = nil) -> String? {
        let cleaned = groups
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        if let preferred, cleaned.contains(preferred) { return preferred }
        return cleaned.first
    }
}

/// 配置的读取与写入。优先 App Group 共享目录，其次扩展内置资源，最后用兜底常量。
public enum ConfigStore {

    private static let containerURLLock = NSLock()
    private static var cachedContainerURL: URL?
    /// v102v：缓存时间戳初始必须是 distantPast（「缓存已过期，先查一次」）。
    /// 原来写成 distantFuture，`Date() < cachedContainerAt` 恒为真 → containerURL() 永远返回初始的
    /// cachedContainerURL(nil)，isContainerWritable() 恒为 false，界面一直显示「App Group 不可用」，
    /// 而真实容器其实存在且可写（诊断明细里 FileManager 直查为「containerURL存在；写探针=可写」）。
    private static var cachedContainerAt = Date.distantPast

    /// v86（代码评审 MAJOR）：`ProxyLog.fileURL()` 每条日志都会调到这里，原来每次都是一次系统调用。
    /// 这里缓存结果：成功缓存 1 小时，失败 30 秒后重试。
    /// v101：删掉了 `/var/mobile/Library/Preferences/CloudPanDirect` 那条伪签名回退分支。
    public static func containerURL() -> URL? {
        containerURLLock.lock()
        if Date() < cachedContainerAt {
            let value = cachedContainerURL
            containerURLLock.unlock()
            return value
        }
        containerURLLock.unlock()

        let resolved = applicationGroupContainerURL(AppGroup.identifier)

        containerURLLock.lock()
        cachedContainerURL = resolved
        cachedContainerAt = Date().addingTimeInterval(resolved == nil ? 30 : 3600)
        containerURLLock.unlock()
        return resolved
    }

    /// Darwin 上走 App Group 容器；Linux 工具链没有这个接口（回归测试只验纯逻辑），统一返回 nil。
    private static func applicationGroupContainerURL(_ identifier: String) -> URL? {
        #if canImport(os)
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
        #else
        _ = identifier
        return nil
        #endif
    }

    /// v100（评审 MAJOR）：`containerURL() != nil` 不代表能写（容器存在但无写权限时同样是真值），
    /// 界面会因此假报「已写盘」。这里真写一个探针文件判定：成功缓存 1 小时，失败 60 秒后重试。
    private static var cachedWritable: Bool?
    private static var cachedWritableAt = Date.distantPast

    public static func isContainerWritable() -> Bool {
        containerURLLock.lock()
        if Date() < cachedWritableAt, let value = cachedWritable {
            containerURLLock.unlock()
            return value
        }
        containerURLLock.unlock()

        var writable = false
        if let dir = containerURL() {
            let probe = dir.appendingPathComponent(".write-probe")
            writable = (try? Data("ok".utf8).write(to: probe, options: .atomic)) != nil
            try? FileManager.default.removeItem(at: probe)
        }

        containerURLLock.lock()
        cachedWritable = writable
        cachedWritableAt = Date().addingTimeInterval(writable ? 3600 : 60)
        containerURLLock.unlock()
        return writable
    }

    /// 每个方案一份配置：云盘 `svpn.json`，反诈 `fraud-svpn.json`。
    public static func configURL(_ profile: ProxyProfile) -> URL? {
        containerURL()?.appendingPathComponent(profile.kind.configFileName)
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
    public static func load(bundle: Bundle = .main, profile: ProxyProfile = ProfileStore.load()) -> ProxyConfig {
        if let url = configURL(profile), let config = load(from: url), config.validationIssues().isEmpty {
            return config
        }
        // 反诈/百度没存过自己的配置时，用按它自己的方案现造的那份，别拿云盘的 svpn.json 顶。
        if profile.kind != .pan {
            return defaultConfig(for: profile)
        }
        if let url = bundle.url(forResource: "svpn", withExtension: "json"),
           let config = load(from: url),
           config.validationIssues().isEmpty {
            return config
        }
        return .fallback
    }

    /// 当前方案的免流网关（扩展与 App 都走这里）。
    public static func loadGateway() -> GatewayPolicy? {
        loadGateway(ProfileStore.load())
    }

    /// 按方案取网关：先读该方案自己的 json（App 里改过的网关+优先项），否则用内置预设。
    /// `pathHost`/`name`/`delHost` 一律以当前方案为准 —— 换 A/B 后缀或换方案时，
    /// 存着的旧后缀不会跟着串过去。
    public static func loadGateway(_ profile: ProxyProfile) -> GatewayPolicy? {
        let template = profile.defaultPolicy
        guard let url = containerURL()?.appendingPathComponent(profile.kind.gatewayFileName),
              let data = try? Data(contentsOf: url),
              var policy = try? JSONDecoder().decode(GatewayPolicy.self, from: data),
              !policy.servers.isEmpty else {
            return template
        }
        policy.pathHost = template.pathHost
        policy.name = template.name
        policy.note = template.note
        policy.suffixHosts = template.suffixHosts
        policy.delHost = template.delHost
        // v88：百度直连的免流身份是固定请求头，也必须以方案模板为准（老存档里没有这一项）。
        policy.identityHeaders = template.identityHeaders
        return policy
    }

    /// 把某个方案的网关写回它自己的文件。
    @discardableResult
    public static func saveGateway(_ policy: GatewayPolicy, for profile: ProxyProfile) -> Bool {
        guard let url = containerURL()?.appendingPathComponent(profile.kind.gatewayFileName) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(policy) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// 把配置写回 App Group，扩展在下次启动隧道时读取。
    @discardableResult
    public static func save(_ config: ProxyConfig, for profile: ProxyProfile = ProfileStore.load()) -> Bool {
        guard let url = configURL(profile) else {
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

    /// 当前方案在没有自定义文件时的默认配置（反诈按它的后缀现造，百度按请求头形态现造）。
    public static func defaultConfig(for profile: ProxyProfile) -> ProxyConfig {
        switch profile.kind {
        case .pan: return .fallback
        case .fraud: return .fraud(suffix: profile.fraudSuffix)
        case .baidu: return .baidu()
        }
    }

    /// 原始 JSON 文本，供 App 内的配置编辑器展示。
    public static func rawJSON(bundle: Bundle = .main, for profile: ProxyProfile = ProfileStore.load()) -> String {
        if let url = configURL(profile), let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        if profile.kind != .pan {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            if let data = try? encoder.encode(defaultConfig(for: profile)),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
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
    public static func saveRawJSON(_ text: String, for profile: ProxyProfile = ProfileStore.load()) -> Result<ProxyConfig, ConfigError> {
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
        guard save(config, for: profile) else {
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

    #if canImport(os)
    private static let logger = Logger(subsystem: "com.zaka.baidudirect", category: "proxy")
    #endif
    private static let queue = DispatchQueue(label: "com.zaka.baidudirect.proxy.log")
    /// 保留行数上限：导出时「最近连接明细」与日志全文都按它裁剪。
    private static let maxLines = 3000
    /// 超限裁剪后保留的行数（比 maxLines 少一截，避免每次追加都重写文件）。
    private static let trimLines = 2000
    /// 文件体积上限，超过才裁一次；平时都是纯追加，不再每条日志重写整个文件。
    private static let maxBytes = 512 * 1024
    private static let fileName = "proxy.log"

    /// v99：内存里的环形日志。App Group 拿不到（签名未带该授权）时文件根本写不进去，
    /// 以前扩展就一行日志都不留，App 里「查看当前日志」「代理日志」永远是空的。
    /// 现在无论文件能不能写，日志都先进内存；App 侧再用 providerMessage 的 "log" 命令向扩展要。
    private static var memoryLines: [String] = []
    /// v100：800 → 2000。直连名单自动收录要读最近 2000 行，原来内存只留 800 行，
    /// App Group 不可写时那一步等于只看到了 40% 的样本。
    private static let memoryLimit = 2000

    public static func info(_ message: String) {
        #if canImport(os)
        logger.info("\(message, privacy: .public)")
        #endif
        append("I", message)
    }

    public static func error(_ message: String) {
        #if canImport(os)
        logger.error("\(message, privacy: .public)")
        #endif
        append("E", message)
    }

    public static func fileURL() -> URL? {
        ConfigStore.containerURL()?.appendingPathComponent(fileName)
    }

    /// 读最近若干条日志，供 App 诊断区展示。文件读不到（App Group 不可用）时回内存缓冲。
    public static func recentLines(limit: Int = 40) -> [String] {
        if let url = fileURL(), let text = try? String(contentsOf: url, encoding: .utf8) {
            let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
            if !lines.isEmpty { return Array(lines.suffix(max(1, limit))) }
        }
        return queue.sync { Array(memoryLines.suffix(max(1, limit))) }
    }

    /// 日志全文，供「导出诊断日志」整份带走。
    public static func fullText() -> String {
        if let url = fileURL(), let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            return text
        }
        return queue.sync { memoryLines.joined(separator: "\n") }
    }

    public static func clearFile() {
        if let url = fileURL() {
            try? Data().write(to: url, options: .atomic)
        }
        // 用 sync：清空后立刻读（查看日志/导出）时不会拿到还没执行的旧内存日志。
        queue.sync { memoryLines.removeAll() }
    }

    private static func append(_ level: String, _ message: String) {
        // 一条日志一行：消息里的换行折成「⏎」，否则导出后按行解析会断。
        let flat = message
            .replacingOccurrences(of: "\r\n", with: " ⏎ ")
            .replacingOccurrences(of: "\n", with: " ⏎ ")
        queue.async {
            // v102u：时间戳在串行队列里取，DateFormatter 不再被多线程并发调用。
            let line = "\(timestamp()) \(level) \(flat)"
            memoryLines.append(line)
            if memoryLines.count > memoryLimit { memoryLines.removeFirst(memoryLines.count - memoryLimit) }
            guard let url = fileURL() else { return }
            let manager = FileManager.default
            if !manager.fileExists(atPath: url.path) {
                manager.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data((line + "\n").utf8))
                let size = try handle.offset()
                if size > UInt64(maxBytes) { trim(url) }
            } catch {
                return
            }
        }
    }

    /// 超限时裁成最近 `maxLines` 行。只在体积越线那一刻做一次，平时都是纯追加。
    private static func trim(_ url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        let kept = lines.suffix(trimLines)
        try? Data((kept.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
    }

    /// 只在日志串行队列内调用。
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static func timestamp() -> String {
        timeFormatter.string(from: Date())
    }
}
