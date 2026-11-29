import CFNetwork
import SwiftUI

struct ContentView: View {

    @StateObject private var controller = TunnelController()
    @StateObject private var downloader = DirectDownloader()
    @State private var downloadURL = ""
    @State private var shareCode = ""
    @State private var gatewayIndex = 3
    @State private var showingEditor = false
    @State private var alertMessage: String?
    /// 代理流量日志（TRAFFIC 行）：哪条连接、走了哪个出口。
    @State private var trafficLines: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if trafficLines.isEmpty {
                        Text("还没有流量经过代理。启用隧道并把代理范围选成「全部网页流量」，然后用 Safari 随便开个网页，这里会逐条出现：哪个站点 → 走了哪个网关、花了多少毫秒。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(trafficLines, id: \.self) { line in
                            Text(line)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    HStack {
                        Text("代理日志（最近 30 条）")
                        Spacer()
                        Button("刷新") { refreshTrafficLog() }
                            .font(.caption)
                        Button("清空") {
                            ProxyLog.clearFile()
                            refreshTrafficLog()
                        }
                        .font(.caption)
                    }
                }

                Section("状态") {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(controller.isActive ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(controller.statusText)
                                .font(.headline)
                            Text(controller.config.note.isEmpty ? controller.config.name : controller.config.note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if controller.isBusy {
                            ProgressView()
                        }
                    }
                    Toggle("启用隧道", isOn: tunnelBinding)
                        .disabled(controller.isBusy)
                }

                Section("生效规则") {
                    ForEach(RuleEngine.summaryLines(config: controller.config), id: \.self) { line in
                        Text(line)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                }

                Section("配置") {
                    Button("编辑配置文件") {
                        showingEditor = true
                    }
                    Button("重新读取配置") {
                        controller.reloadConfig()
                    }
                }

                Section("直连下载（不经隧道）") {
                    TextField("粘贴分享链接或下载直链", text: $downloadURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("提取码（可选，分享需要时才填）", text: $shareCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("网关", selection: $gatewayIndex) {
                        ForEach(Array(GatewayPolicy.cloudPanDirect.servers.enumerated()), id: \.offset) { item in
                            Text("\(item.element.name)  \(item.element.host)").tag(item.offset)
                        }
                    }
                    HStack {
                        Button("解析并下载") {
                            let servers = GatewayPolicy.cloudPanDirect.servers
                            guard servers.indices.contains(gatewayIndex) else { return }
                            downloader.startSmart(input: downloadURL,
                                                  shareCode: shareCode,
                                                  gateway: servers[gatewayIndex])
                        }
                        .disabled(downloader.running || downloadURL.isEmpty)
                        Spacer()
                        Button("取消") { downloader.cancel() }
                            .disabled(!downloader.running)
                    }
                    if !downloader.resolveLog.isEmpty {
                        Text("解析日志")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(Array(downloader.resolveLog.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if downloader.running || downloader.progress > 0 {
                        ProgressView(value: downloader.progress)
                    }
                    Text(downloader.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if downloader.speedText != "-" {
                        Text(downloader.speedText)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if let saved = downloader.savedURL {
                        ShareLink(item: saved) {
                            Text("分享 / 导出文件")
                        }
                    }
                    Text("这条路不走 VPN 扩展：App 用系统的 HTTP 代理能力把请求交给联通网关（CONNECT \(GatewayPolicy.cloudPanDirect.pathHost):443），所以不受签名权限影响。实测苏州、北京等四个网关都能回 200。\n分享链接会自动解析成直链：QueryShareInfo → ShareFileDetail → GetDownloadUrl，每一步都会写在上面「解析日志」里，失败时看它就知道卡在哪。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("免流出口") {
                    Toggle("使用云盘直连网关", isOn: Binding(
                        get: { controller.gatewayEnabled },
                        set: { newValue in Task { await controller.applyGateway(newValue) } }
                    ))
                    .disabled(controller.isBusy)
                    Text("取自 Mihomo X v1.9.82《云盘直连》：TCP 连到联通网关，用 CONNECT \(GatewayPolicy.cloudPanDirect.pathHost):443 建隧道，命中规则的流量从这里出去。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(GatewayPolicy.cloudPanDirect.servers, id: \.name) { server in
                        Text("\(server.name)  \(server.host):\(server.port)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text("网关按顺序尝试，连不上自动换下一个；全部失败会回退直连（不免流，但不会断网）。重新连接后生效。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("代理地址") {
                    Toggle("用隧道地址 198.18.0.1（实验）", isOn: Binding(
                        get: { controller.proxyAddressMode == .tunnel },
                        set: { newValue in
                            Task { await controller.applyProxyAddressMode(newValue ? .tunnel : .loopback) }
                        }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.proxyAddressMode == .tunnel
                         ? "系统代理指向 198.18.0.1:7078，并把该地址的 /32 纳入隧道路由——让系统认为「代理就在隧道里」。绑定失败会自动回落到 127.0.0.1。"
                         : "系统代理指向 127.0.0.1:7078，不接管任何路由。若自检显示代理没生效，切到隧道地址再试。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("切换后需重新连接隧道。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("代理范围") {
                    Toggle("接管全部网页流量", isOn: Binding(
                        get: { controller.scope == .all },
                        set: { newValue in Task { await controller.applyScope(newValue ? .all : .matched) } }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.scope == .all
                         ? "所有 App 的 HTTP/HTTPS 都交给本地代理：命中规则的改写后走免流通道，没命中的按原样直连。"
                         : "只代理规则里点名的域名（\(controller.config.matchHosts.isEmpty ? "当前未配置" : controller.config.matchHosts.joined(separator: "、"))），其它 App 完全不受影响。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("隧道不接管任何 IP 路由，所以打开这个开关也不会断网。代价是绕过系统代理的流量（HTTP/3、自定义协议）不会免流，仍然按原样直连。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("诊断") {
                    Button("刷新诊断") {
                        Task { await controller.refreshDiagnostics() }
                    }
                    Button("自检：请求是否走了代理") {
                        Task { await controller.runSelfTest() }
                    }
                    Button("直连测试：五个网关是否可用（不经隧道）") {
                        Task { await controller.runGatewayProbe() }
                    }
                    if let text = controller.selfTestText {
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let text = controller.gatewayProbeText {
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(controller.gatewayProbeResults) { result in
                        Text(result.summary)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(result.reachable ? .green : .secondary)
                    }
                    if let d = controller.diagnostics {
                        Text("App Group 可用：\(controller.appGroupAvailable ? "是" : "否")（否则扩展日志写不进也读不到）")
                        Text("本地日志条数：\(controller.logLineCount)")
                        Text("扩展运行：\(d.running ? "是" : "否")")
                        Text("网络设置下发：\(d.settingsApplied ? "成功" : "未完成")")
                        Text("代理范围：\(d.scopeText)")
                        Text("免流出口：\(d.gatewayText)")
                        Text("网关列表：\(d.gatewayServersText)")
                        Text("当前网关：\(d.activeGatewayText)")
                        Text("代理地址：\(d.listenHost):\(d.listenPort)")
                        Text("代理地址走法：\(d.addressModeText)")
                        Text("已绑定监听：\(d.boundHostsText)")
                        Text("改写域名：\(d.matchHostsText)")
                        Text("代理连接数：\(d.proxyConnections)")
                        Text("隧道内 IP 包：\(d.packetCount)（正常应为 0）")
                        if !d.lastError.isEmpty {
                            Text("\(d.running ? "最近错误" : "扩展响应")：\(d.lastError)")
                        }
                        if let log = d.recentLog, !log.isEmpty {
                            Text("扩展日志（App Group · 最近 \(log.count) 条）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(controller.diagnosticHint)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("使用说明") {
                    Text("隧道只下发系统代理，不接管任何 IP 路由，因此打开后设备照常有网。免流改写只作用在规则点名的域名上，命中后改投免流 IP；没命中的请求原样直连。首次使用需在系统设置里允许 VPN 配置，并在开发者证书处信任本应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(controller.config.name)
            .sheet(isPresented: $showingEditor) {
                ConfigEditorView(
                    initialText: ConfigStore.rawJSON(),
                    onSave: { text in
                        let result = controller.saveConfigText(text)
                        switch result {
                        case .success:
                            return nil
                        case .failure(let error):
                            return error.errorDescription ?? "保存失败"
                        }
                    }
                )
            }
            .alert("提示", isPresented: alertBinding) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .onChange(of: controller.errorMessage) { newValue in
                if let newValue {
                    alertMessage = newValue
                    controller.errorMessage = nil
                }
            }
            .task {
                while !Task.isCancelled {
                    refreshTrafficLog()
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    /// 从 App Group 的 proxy.log 里挑出 TRAFFIC 行，转成「时间 目标 → 出口」。
    private func refreshTrafficLog() {
        let lines = ProxyLog.recentLines(limit: 300)
        var out: [String] = []
        for line in lines where line.contains(" TRAFFIC ") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            if parts.count == 3 {
                let body = parts[2].replacingOccurrences(of: "TRAFFIC ", with: "")
                out.append("\(parts[0])  \(body)")
            } else {
                out.append(line)
            }
        }
        trafficLines = Array(out.suffix(30).reversed())
    }

    private var tunnelBinding: Binding<Bool> {
        Binding(
            get: { controller.isActive },
            set: { newValue in
                Task {
                    if newValue {
                        await controller.start()
                    } else {
                        controller.stop()
                    }
                }
            }
        )
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { newValue in
                if !newValue { alertMessage = nil }
            }
        )
    }
}

/// 直接编辑与 `svpn.json` 同构的配置文本，保存前会做结构与取值校验。
struct ConfigEditorView: View {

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
            .navigationTitle("svpn.json")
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

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}

/// App 内的直连下载器：不依赖网络扩展与 App Group。
/// 用 `URLSessionConfiguration.connectionProxyDictionary` 把请求交给联通 HTTP 网关，
/// 由系统先对网关发 `CONNECT <域名>:443`，再在隧道里跑 TLS。
final class DirectDownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {

    @Published private(set) var statusText = "未开始"
    @Published private(set) var progress: Double = 0
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var speedText = "-"
    @Published private(set) var savedURL: URL?
    @Published private(set) var running = false
    @Published private(set) var gatewayText = ""
    @Published private(set) var resolveLog: [String] = []

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var lastBytes: Int64 = 0
    private var lastTick = Date()

    /// 先解析分享链接，再下载。解析失败只写日志，不会发起下载。
    func startSmart(input: String, shareCode: String, gateway: GatewayEndpoint) {
        guard !running else { return }
        statusText = "正在解析链接…"
        resolveLog = []
        Task { [weak self] in
            let outcome = await WoShareResolver.resolve(input: input, manualCode: shareCode)
            await MainActor.run {
                guard let self else { return }
                self.resolveLog = outcome.log
                if let url = outcome.url {
                    self.download(url: url, gateway: gateway)
                } else {
                    self.statusText = "解析没拿到直链，看「解析日志」最后几行"
                }
            }
        }
    }

    func start(urlText: String, gateway: GatewayEndpoint) {
        guard !running else { return }
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            statusText = "链接不合法：需要完整的 http(s) 地址"
            return
        }
        download(url: url, gateway: gateway)
    }

    private func download(url: URL, gateway: GatewayEndpoint) {
        guard !running else { return }

        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 3600
        // iOS 上只暴露 HTTP 代理键（kCFNetworkProxiesHTTPS* 在 iOS 不可用）。
        // 对 https 请求，CFNetwork 会先用这组设置向网关发 CONNECT，再在隧道里跑 TLS。
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: true,
            kCFNetworkProxiesHTTPProxy: gateway.host,
            kCFNetworkProxiesHTTPPort: gateway.port
        ]

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session

        gatewayText = "\(gateway.name) \(gateway.host):\(gateway.port)"
        statusText = "正在经 \(gateway.name) 建立隧道…"
        progress = 0
        receivedBytes = 0
        totalBytes = 0
        speedText = "-"
        savedURL = nil
        lastBytes = 0
        lastTick = Date()
        running = true

        let task = session.downloadTask(with: url)
        self.task = task
        task.resume()
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
        session = nil
        task = nil
        running = false
        statusText = "已取消"
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let interval = now.timeIntervalSince(lastTick)
        var speed = ""
        if interval >= 0.5 {
            let delta = Double(totalBytesWritten - lastBytes)
            speed = String(format: "%.1f MB/s", delta / interval / 1_048_576)
            lastBytes = totalBytesWritten
            lastTick = now
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.receivedBytes = totalBytesWritten
            if totalBytesExpectedToWrite > 0 {
                self.totalBytes = totalBytesExpectedToWrite
                self.progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            }
            if !speed.isEmpty {
                let total = self.totalBytes > 0 ? self.megabytes(self.totalBytes) : "未知"
                self.speedText = "\(speed) · \(self.megabytes(totalBytesWritten)) / \(total)"
            }
            self.statusText = "下载中（经 \(self.gatewayText)）"
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let suggested = downloadTask.response?.suggestedFilename
            ?? "wo-pan-\(Int(Date().timeIntervalSince1970)).bin"
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(suggested)
        try? FileManager.default.removeItem(at: target)
        do {
            try FileManager.default.moveItem(at: location, to: target)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.savedURL = target
                self.progress = 1
                self.running = false
                self.statusText = "下载完成：\(suggested)（\(self.megabytes(self.receivedBytes))）"
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.running = false
                self?.statusText = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.running = false
            let ns = error as NSError
            var text = "失败：\(ns.localizedDescription)（code \(ns.code)）"
            if ns.code == NSURLErrorCannotConnectToHost
                || ns.code == NSURLErrorTimedOut
                || ns.code == NSURLErrorNetworkConnectionLost {
                text += "。网关可能不通，换一个再试"
            }
            self.statusText = text
        }
    }

    private func megabytes(_ bytes: Int64) -> String {
        String(format: "%.2f MB", Double(bytes) / 1_048_576)
    }
}
