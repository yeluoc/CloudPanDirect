import SwiftUI
import UIKit

/// v90：共用模型与桥接组件（网关行、导出文件壳、系统分享面板）。

struct GatewayRow: Identifiable {
    let id = UUID()
    var name: String
    var host: String
    var port: String

    /// v100：延迟 / 403 的缓存键，必须与 `TunnelController.measureGateway` 写入的键一致。
    var key: String {
        "\(host.trimmingCharacters(in: .whitespaces)):\(port.trimmingCharacters(in: .whitespaces))"
    }

    static func rows(from policy: GatewayPolicy) -> [GatewayRow] {
        policy.servers.map { GatewayRow(name: $0.name, host: $0.host, port: String($0.port)) }
    }

    var endpoint: GatewayEndpoint? {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Int(port.trimmingCharacters(in: .whitespaces)),
              (1...65535).contains(value) else { return nil }
        return GatewayEndpoint(name: name.trimmingCharacters(in: .whitespaces).isEmpty ? trimmed : name, host: trimmed, port: value)
    }
}

/// 待分享的导出文件（URL 本身不满足 Identifiable，套一层给 `.sheet(item:)` 用）。

struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// 系统分享面板：AirDrop / 存储到「文件」/ 微信 都能把导出文件发出去。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 内置免流配置原文（Mihomo X v1.9.82 `data/proxies/*.yaml`）：只读展示，可导出。
