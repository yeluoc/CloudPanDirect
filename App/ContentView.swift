import CFNetwork
import SwiftUI

struct ContentView: View {

    @StateObject private var controller = TunnelController()
    @State private var showingEditor = false
    @State private var alertMessage: String?
    /// 代理流量日志（TRAFFIC 行）：哪条连接、走了哪个出口。
    @State private var trafficLines: [String] = []
    @StateObject private var downloader = InAppDownloader()
    @State private var downloadInput = ""
    @State private var downloadCode = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if trafficLines.isEmpty {
                        Text(controller.scope == .all
                             ? "全局代理已开启，但还没有流量经过。用 Safari 随便开个网页，这里会逐条出现：哪个站点 → 走了哪个网关、花了多少毫秒。"
                             : "当前是「仅规则域名」模式，只有命中规则的连接会进代理。打开下面「接管全部网页流量」，整机流量才会逐条记在这里。")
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
                        Text(controller.scope == .all ? "全局代理日志（最近 30 条）" : "代理日志（最近 30 条）")
                        Spacer()
                        Button("刷新") { refreshTrafficLog() }
                            .font(.caption)
                        Button("清空") {
                            ProxyLog.clearFile()
                            controller.refreshSystemProxy()
                    refreshTrafficLog()
                        }
                        .font(.caption)
                    }
                }

                Section("App 内下载（不需要隧道）") {
                    TextField("粘贴云盘分享链接、提取码或下载直链", text: $downloadInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("提取码（分享链接里带的话可留空）", text: $downloadCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Button("解析并下载") {
                            Task { await downloader.start(input: downloadInput, code: downloadCode) }
                        }
                        .disabled(downloader.isRunning || downloadInput.isEmpty)
                        if downloader.isRunning {
                            Button("取消") { downloader.cancel() }
                                .foregroundStyle(.red)
                        }
                    }
                    if downloader.isRunning || downloader.progress > 0 {
                        ProgressView(value: min(max(downloader.progress, 0), 1))
                        Text(downloader.speedText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(downloader.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let file = downloader.savedFile {
                        Text("已保存：\(file.lastPathComponent)（「文件」App → 我的 iPhone → 云盘直连）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !downloader.logLines.isEmpty {
                        ForEach(Array(downloader.logLines.suffix(6).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("这条链路不依赖 VPN，也不需要扩展权限：App 自己在 127.0.0.1:7078 起中继，把裸 CONNECT 交给联通网关，TLS 端到端。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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
                    Button("重装 VPN 配置（删掉重建）") {
                        Task { await controller.resetConfiguration() }
                    }
                    if controller.isBusy {
                        Text("正在与系统协商 VPN 配置…（超过 20 秒会自动放弃并给出原因）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let text = controller.errorMessage {
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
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

                Section("代理范围") {
                    Toggle("全部站点走免流网关", isOn: Binding(
                        get: { controller.scope == .all },
                        set: { newValue in Task { await controller.applyScope(newValue ? .all : .matched) } }
                    ))
                    .disabled(controller.isBusy)
                    Text(controller.scope == .all
                         ? "每一条 TCP 流只要拿得到主机名就交给联通网关（全站免流尝试；网关全失败自动直连）。"
                         : "只有规则点名的域名（\(controller.config.matchHosts.isEmpty ? "当前未配置" : controller.config.matchHosts.joined(separator: "、"))）交给联通网关，其余流直连原目标。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("逐流接管：不接管任何 IP 路由，微信/游戏/语音都不受影响；UDP 原样透传，只有能拿到主机名的 TCP 才可能走免流网关。")
                        .font(.caption2)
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
                        Text("接管方式：逐流（NEAppProxyProvider · 不接管任何路由）")
                        Text("TCP 流：\(d.tcpFlows ?? 0)｜UDP 流：\(d.udpFlows ?? 0)｜运行 \(d.uptimeSeconds ?? 0) 秒")
                        Text("出口：网关 \(d.gatewayFlows ?? 0) 条｜直连 \(d.directFlows ?? 0) 条｜失败 \(d.failedFlows ?? 0) 条")
                        Text("扩展出网：\(d.extProbe ?? "未测")（扩展自己的连接能不能出去）")
                        Text("改写域名：\(d.matchHostsText)")
                        Text("流总数：\(d.proxyConnections)")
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
                    Text("这一版换成 App 代理（NEAppProxyProvider）：系统把每一条 TCP/UDP 流交给扩展，扩展逐条决定走联通网关还是直连，不接管任何路由，所以不会再出现「一开就全网没网」。代价：只有能从流量里认出主机名的连接（HTTPS 的 SNI、HTTP 的 Host）才可能走免流网关，认不出来的按原目标直连。首次使用需在系统设置里允许 VPN 配置，并在开发者证书处信任本应用；扩展的签名描述文件必须含 app-proxy-provider 能力，否则扩展起不来。")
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


// MARK: - App 内下载器

/// 不走系统代理、也不需要 VPN：App 自己起本地中继（127.0.0.1:7078），
/// URLSession 通过 `connectionProxyDictionary` 把请求交给中继，中继再发给联通网关。
/// 之所以要有这一层：网关对带 `Host:` 头的 CONNECT 一律 403，而 CFNetwork 一定会带，
/// 所以必须由中继把 CONNECT 重写成裸请求。
final class InAppDownloader: NSObject, ObservableObject {

    @Published private(set) var statusText = "粘贴分享链接或下载直链，再点「解析并下载」"
    @Published private(set) var progress: Double = 0
    @Published private(set) var speedText = ""
    @Published private(set) var logLines: [String] = []
    @Published private(set) var savedFile: URL?
    @Published private(set) var isRunning = false

    private var server: LocalProxyServer?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var lastStamp = Date()
    private var lastBytes: Int64 = 0

    func start(input: String, code: String) async {
        guard !isRunning else { return }
        await MainActor.run {
            self.isRunning = true
            self.progress = 0
            self.speedText = ""
            self.savedFile = nil
            self.logLines = []
            self.statusText = "解析中…"
        }

        let outcome = await WoShareResolver.resolve(input: input, manualCode: code)
        appendLogs(outcome.log)
        guard let url = outcome.url else {
            finish("解析失败：\(outcome.log.last ?? "没有拿到直链")")
            return
        }
        appendLog("直链：\(url.absoluteString)")

        let relayStarted = await startRelay()
        guard relayStarted else {
            finish("本地中继没起来（端口 \(TunnelConstants.listenPort) 被占用？）先把上一次下载取消再试")
            return
        }
        appendLog("本地中继已监听 \(TunnelConstants.listenHost):\(TunnelConstants.listenPort)，出口=云盘直连网关")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 3600
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: TunnelConstants.listenHost,
            kCFNetworkProxiesHTTPPort as String: Int(TunnelConstants.listenPort)
        ]
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.downloadTask(with: url)
        self.task = task
        lastStamp = Date()
        lastBytes = 0
        await MainActor.run { self.statusText = "连接网关中…" }
        task.resume()
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
        session = nil
        task = nil
        server?.stop()
        server = nil
        finish("已取消")
    }

    private func startRelay() async -> Bool {
        if server != nil { return true }
        let config = ConfigStore.load()
        let gateway = ConfigStore.loadGateway()
        let server = LocalProxyServer(config: config, gateway: gateway, gatewayForAll: true)
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            server.start { started in
                continuation.resume(returning: started)
            }
        }
        if ok { self.server = server } else { server.stop() }
        return ok
    }

    private func exitName() -> String {
        guard let server else { return "本地中继" }
        let name = server.activeGatewayName
        return name.isEmpty ? "本地中继" : "网关 \(name)"
    }

    private func appendLog(_ line: String) {
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 40 { self.logLines.removeFirst(self.logLines.count - 40) }
        }
    }

    private func appendLogs(_ lines: [String]) {
        for line in lines { appendLog(line) }
    }

    private func finish(_ text: String) {
        DispatchQueue.main.async {
            self.isRunning = false
            self.statusText = text
            self.session?.invalidateAndCancel()
            self.session = nil
            self.task = nil
            self.server?.stop()
            self.server = nil
        }
    }

    static func human(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB"]
        var value = Double(max(bytes, 0))
        var index = 0
        while value >= 1024 && index < units.count - 1 {
            value /= 1024
            index += 1
        }
        return String(format: index == 0 ? "%.0f %@" : "%.1f %@", value, units[index])
    }
}

extension InAppDownloader: URLSessionDownloadDelegate {

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStamp)
        var speed: Int64 = 0
        if elapsed >= 0.5 {
            speed = Int64(Double(totalBytesWritten - lastBytes) / elapsed)
            lastStamp = now
            lastBytes = totalBytesWritten
        }
        let exit = exitName()
        DispatchQueue.main.async {
            if totalBytesExpectedToWrite > 0 {
                self.progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
                self.speedText = "\(Self.human(totalBytesWritten)) / \(Self.human(totalBytesExpectedToWrite))" + (speed > 0 ? "  ·  \(Self.human(speed))/s" : "")
            } else {
                self.speedText = "\(Self.human(totalBytesWritten))" + (speed > 0 ? "  ·  \(Self.human(speed))/s" : "")
            }
            self.statusText = "下载中…（出口：\(exit)）"
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = downloadTask.response?.suggestedFilename ?? "download.bin"
        let destination = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        var message = "下载完成：\(name)"
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            DispatchQueue.main.async {
                self.progress = 1
                self.savedFile = destination
            }
        } catch {
            message = "文件保存失败：\(error.localizedDescription)"
        }
        appendLog(message)
        finish(message)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        appendLog("失败：\(error.localizedDescription)")
        finish("下载失败：\(error.localizedDescription)")
    }
}
