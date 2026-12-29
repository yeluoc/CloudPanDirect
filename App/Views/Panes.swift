import SwiftUI

/// v90：从 ContentView 拆出来的弹层/面板（配置编辑、配置原文、实时日志、计费异常日志、自检建议）。

enum SelfCheckAdvice {
    static func text(for result: String) -> String {
        if result.contains("用户态栈接管") {
            return "系统代理没被系统采纳，但请求已被隧道内的用户态栈接管，照样走网关、照样免流，效果一样，可以忽略这条提示。\n\n想消掉它：到「设置 → 通用 → VPN 与设备管理」确认本 App 的 VPN 配置已允许，然后断开、重开一次隧道。"
        }
        if result.contains("只以 IP 包进了隧道") {
            return "请求只以 IP 包进了隧道、没建成 TCP，说明这条流量是 UDP/QUIC。这类不过联通网关，不免流。\n\n怎么办：用普通 HTTPS 网页再试（App 的 HTTP/3、视频的 QUIC 免不了流，只能走 HTTP/2）。"
        }
        if result.contains("这次没观察到新连接") {
            // v82：自检已改成一次性会话，不再输出「完全绕过了隧道」那种结论；
            // 这里按系统代理状态分两档给建议：已设置=采样时差，未设置=代理没被收下。
            if result.contains("系统代理：未设置") {
                return "请求成功了，但隧道没接管这条流量：系统代理显示「未设置」，说明 App 下发的代理配置没有被系统收下。\n\n怎么办：①到「设置 → 通用 → VPN 与设备管理」允许本 App 的 VPN 配置；②关掉再打开「代理范围」里的「接管默认路由」；③断开重开隧道后重试。"
            }
            return "请求成功了，但这次没观察到新连接：系统代理已设置，多数是采样时差，免流不受影响。\n\n想确认：等 3 秒再点一次自检，或直接看「连接明细」里有没有 SESSION 行。"
        }
        if result.contains("请求失败") {
            return "请求失败，隧道没连上外网。\n\n怎么办：①确认当前是联通流量、不是 WiFi；②打开「网关」点「刷新本卡延迟」，换一个延迟低的网关；③断开重开隧道再试。"
        }
        return "自检没有读到「系统代理已生效」。\n\n怎么办：断开重开隧道；仍不行就点「导出诊断日志」发回来。"
    }
}

/// 直接编辑与 `svpn.json` 同构的配置文本，保存前会做结构与取值校验。

struct ConfigEditorView: View {

    let title: String
    let initialText: String
    let onSave: (String) -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.3))
                    )
            }
            .padding()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let message = onSave(text) {
                            errorText = message
                        } else {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                if text.isEmpty { text = initialText }
            }
        }
    }
}

struct PresetConfigView: View {
    let profile: ProxyProfile

    @Environment(\.dismiss) private var dismiss
    @State private var exportFile: ExportFile?

    private var text: String { ConfigStore.rawJSON(for: profile) }

    private var summary: String {
        let policy = ConfigStore.loadGateway(profile)
        let gatewayCount = policy?.servers.count ?? 0
        let identity: String
        switch profile.kind {
        case .pan: identity = "\(policy?.pathHost ?? "hydownload.pan.wo.cn")（@后缀）"
        case .fraud: identity = "\(profile.fraudSuffix)（@后缀）"
        case .baidu: identity = "Host 153.3.236.22:443 + X-T5-Auth（请求头）"
        }
        return [
            "方案：\(profile.title)",
            "配置文件：\(profile.kind.configFileName)",
            "免流身份：\(identity)",
            "网关：\(gatewayCount) 个",
            "直连名单：\(DirectAllowlist.domains(for: profile.kind).count) 条（本方案专用）"
        ].joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .navigationTitle("当前使用的配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导出") {
                        let url = FileManager.default.temporaryDirectory
                            .appendingPathComponent("\(profile.kind.configFileName)")
                        try? text.write(to: url, atomically: true, encoding: .utf8)
                        exportFile = ExportFile(url: url)
                    }
                }
            }
            .sheet(item: $exportFile) { file in
                ShareSheet(items: [file.url])
            }
        }
    }
}


/// v66：App 内直接看当前日志，不用先导出。
/// v99：日志改由外部注入的异步源取（扩展日志优先），App Group 不可写时不再是一片空白。

struct LiveLogView: View {

    let load: @MainActor () async -> [String]
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "日志还是空的（隧道还没产生流量，或扩展还没回话）。" : text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("当前日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("刷新") { Task { await refresh() } }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .refreshable { await refresh() }
            .task { await refresh() }
        }
    }

    @MainActor
    private func refresh() async {
        text = (await load()).joined(separator: "\n")
    }
}

/// v77：计费异常日志查看器。日志落在 App Group 的 `billing-alerts/`，不随启动清日志消失。

struct BillingAlertLogView: View {
    struct LogFile: Identifiable {
        let id: String
        let text: String
    }

    @Environment(\.dismiss) private var dismiss
    @State private var files: [LogFile] = []

    var body: some View {
        NavigationStack {
            List {
                if files.isEmpty {
                    Text("还没有计费异常日志")
                        .foregroundStyle(.secondary)
                }
                ForEach(files) { file in
                    NavigationLink(file.id) {
                        ScrollView {
                            Text(file.text)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .navigationTitle(file.id)
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            .navigationTitle("计费异常日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .refreshable { load() }
            .onAppear { load() }
        }
    }

    private func load() {
        guard let base = ConfigStore.containerURL() else { return }
        let dir = base.appendingPathComponent("billing-alerts", isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        files = urls
            .filter { $0.pathExtension == "txt" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return LogFile(id: url.lastPathComponent, text: text)
            }
    }
}
