import CFNetwork
import SwiftUI

/// v34：彻底换掉架构——不再有 VPN / 描述文件 / 系统代理 / 路由接管。
/// 免流只做一件事：用 App 自己的连接把文件从联通网关取回来。
/// 手机上的其它 App（腾讯视频离线下载、游戏、语音）完全不受影响。
struct ContentView: View {

    @StateObject private var downloader = InAppDownloader()
    @State private var input = ""
    @State private var code = ""
    @State private var showLog = true

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("本版不使用 VPN、不装描述文件、不改系统代理。手机其它 App 完全不受影响；免流只作用在下面这个下载里。")
                        .font(.callout)
                    Text("能免流的是联通云盘分享链接（或它给出的下载直链）；解析、取文件都经联通网关，出口显示在进度里。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("下载什么") {
                    TextField("云盘分享链接 / 下载直链", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("提取码（链接自带就留空）", text: $code)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Button(downloader.isRunning ? "下载中…" : "解析并下载") {
                            Task { await downloader.start(input: input, code: code) }
                        }
                        .disabled(downloader.isRunning || input.isEmpty)
                        if downloader.isRunning {
                            Button("取消", role: .destructive) { downloader.cancel() }
                        }
                    }
                }

                Section("进度") {
                    Text(downloader.statusText)
                        .font(.callout)
                    if downloader.progress > 0 {
                        ProgressView(value: downloader.progress)
                    }
                    if !downloader.speedText.isEmpty {
                        Text(downloader.speedText)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let file = downloader.savedFile {
                        Text("已保存：\(file.lastPathComponent)")
                            .font(.caption)
                        Text("位置：文件 App → 我的 iPhone → 联通云盘直连")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    DisclosureGroup("日志（\(downloader.logLines.count) 条）", isExpanded: $showLog) {
                        if downloader.logLines.isEmpty {
                            Text("还没有记录。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(downloader.logLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .navigationTitle("联通云盘直连")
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
